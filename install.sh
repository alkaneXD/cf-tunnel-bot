#!/usr/bin/env bash
#
# cf-tunnel-bot installer
# https://github.com/alkaneXD/cf-tunnel-bot
#
# Expose any localhost port to the internet with a Telegram message:
#     /tunnel 3000 app.example.com
#
# What this script sets up:
#   1. cloudflared (connector) on THIS machine, attached to a remotely-managed
#      Cloudflare Tunnel — outbound-only, no port forwarding.
#   2. A tiny Telegram bot deployed to a free Cloudflare Worker (via the raw
#      Cloudflare API — no Node, no wrangler needed) that adds/removes tunnel
#      routes + DNS records on command.
#
# Usage (interactive):
#   curl -fsSL https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main/install.sh | sudo bash
#
# Non-interactive (cloud-init/CI) — these three are REQUIRED without a TTY:
#   CFTB_TG_TOKEN=... CFTB_CF_TOKEN=... CFTB_CHAT_ID=... sudo -E bash install.sh
#
# Requirements: Linux with systemd, root. (curl and jq are auto-installed if missing.)
#
# MIT License — (c) 2026 alkaneXD

set -u -o pipefail

# ---------------------------------------------------------------- constants --
REPO_RAW="${CFTB_REPO_RAW:-https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main}"
CF_API="https://api.cloudflare.com/client/v4"
COMPAT_DATE="2026-05-01"
STATE_DIR="/etc/cf-tunnel-bot"
STATE_FILE="$STATE_DIR/state.env"
TGAPI_EXTRA_CONF=""

# Optional inputs (interactive fallbacks exist when a TTY is available):
#   CFTB_TG_TOKEN            Telegram bot token from @BotFather   (REQUIRED without TTY)
#   CFTB_CF_TOKEN            Cloudflare API token                 (REQUIRED without TTY)
#   CFTB_CHAT_ID             comma-separated Telegram chat/user id allowlist (REQUIRED without TTY)
#   CFTB_ACCOUNT_ID          Cloudflare account id (required without TTY if the token sees several)
#   CFTB_TUNNEL_NAME         tunnel name        (default: cf-tunnel-bot)
#   CFTB_WORKER_NAME         worker script name (default: cf-tunnel-bot)
#   CFTB_SUBDOMAIN           workers.dev subdomain to register if the account has none
#   CFTB_REPLACE_CONNECTOR=1 allow replacing an existing cloudflared service without a TTY

# ------------------------------------------------------------------- output --
if [ -t 2 ]; then
  BOLD=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; CYN=$'\e[36m'; RST=$'\e[0m'
else
  BOLD=""; DIM=""; RED=""; GRN=""; YLW=""; CYN=""; RST=""
fi
say()  { printf '%s\n' "$*" >&2; }
ok()   { say "  ${GRN}✓${RST} $*"; }
warn() { say "  ${YLW}!${RST} $*"; }
die()  { say ""; say "${RED}✗ ERROR:${RST} $*"; exit 1; }
step() { say ""; say "${BOLD}${CYN}[$1/8]${RST} ${BOLD}$2${RST}"; }

# ------------------------------------------------------------- interactivity --
# Under `curl | bash` stdin is the pipe, so prompts must read from /dev/tty.
# NB: actually OPEN /dev/tty to test — [ -r /dev/tty ] is a permission check that
# passes on headless hosts (cloud-init/cron/systemd) where open() fails with ENXIO.
TTY_OK=0
if ( : </dev/tty >/dev/tty ) 2>/dev/null; then TTY_OK=1; fi

ask() { # ask "prompt" "default" — result in $REPLY_VALUE
  local prompt=$1 def=${2:-}
  REPLY_VALUE=""
  if [ "$TTY_OK" = 1 ]; then
    if [ -n "$def" ]; then
      printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
    else
      printf '%s: ' "$prompt" > /dev/tty
    fi
    IFS= read -r REPLY_VALUE < /dev/tty || true
  fi
  [ -n "$REPLY_VALUE" ] || REPLY_VALUE=$def
}

ask_secret() { # ask_secret "prompt" — result in $REPLY_VALUE (no echo)
  local prompt=$1
  REPLY_VALUE=""
  [ "$TTY_OK" = 1 ] || return 0
  printf '%s: ' "$prompt" > /dev/tty
  IFS= read -rs REPLY_VALUE < /dev/tty || true
  printf '\n' > /dev/tty
}

confirm() { # confirm "question" "Y|N"(default) — returns 0=yes
  local prompt=$1 def=${2:-Y} ans
  if [ "$TTY_OK" != 1 ]; then [ "$def" = Y ]; return; fi
  if [ "$def" = Y ]; then printf '%s [Y/n]: ' "$prompt" > /dev/tty
  else printf '%s [y/N]: ' "$prompt" > /dev/tty; fi
  IFS= read -r ans < /dev/tty || true
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

# ---------------------------------------------------------------- api helpers --
# Secrets travel via curl config files in a root-only tmpdir — never in argv
# (argv is world-readable in /proc while curl runs).
cf_hdr() { printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" > "$TMPD/cf.hdr"; }

cfapi() { # cfapi METHOD PATH [JSON_BODY] — prints response body; retries on 429/transport
  local method=$1 path=$2 body=${3:-} out code
  cf_hdr
  local args=(-sS --max-time 60 -X "$method" "$CF_API$path" -K "$TMPD/cf.hdr")
  [ -n "$body" ] && args+=(-H "Content-Type: application/json" --data "$body")
  for _ in 1 2 3; do
    out=$(curl "${args[@]}" -w $'\n%{http_code}' 2>/dev/null) || { sleep 3; continue; }
    code=${out##*$'\n'}
    out=${out%$'\n'*}
    if [ "$code" = "429" ]; then warn "Cloudflare API rate limited, backing off 20s…"; sleep 20; continue; fi
    printf '%s' "$out"
    return 0
  done
  printf '%s' "${out:-}"
}

cf_errs() { printf '%s' "$1" | jq -r '[.errors[]? | "\(.code // "?"): \(.message // "?")"] | join("; ")' 2>/dev/null; }
cf_ok()   { printf '%s' "$1" | jq -e '.success == true' >/dev/null 2>&1; }

tgapi() { # tgapi METHOD [curl args...] — bot token + extra secret params go via config file
  local method=$1; shift
  {
    printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TG_TOKEN" "$method"
    [ -n "$TGAPI_EXTRA_CONF" ] && printf '%s\n' "$TGAPI_EXTRA_CONF"
  } > "$TMPD/tg.cfg"
  curl -sS --max-time 70 -K "$TMPD/tg.cfg" "$@" 2>/dev/null
}

merge_ids() { # merge_ids "1,2" "3,1" → "1,2,3" (order-preserving dedupe)
  printf '%s\n' "$@" | tr ',' '\n' | sed '/^$/d' | awk '!seen[$0]++' | paste -sd, -
}

# =============================================================================
say ""
say "${BOLD}  cf-tunnel-bot installer${RST}"
say "${DIM}  Telegram-controlled Cloudflare Tunnel — /tunnel <port> <host>${RST}"
say "${DIM}  https://github.com/alkaneXD/cf-tunnel-bot${RST}"

# ------------------------------------------------------- [1/8] system checks --
step 1 "System checks"

[ "$(id -u)" = 0 ] || die "Run as root, e.g.:
  curl -fsSL $REPO_RAW/install.sh | sudo bash"

[ -d /run/systemd/system ] || die "systemd is required (cloudflared runs as a systemd service)."

if [ "$TTY_OK" != 1 ]; then
  if [ -z "${CFTB_TG_TOKEN:-}" ] || [ -z "${CFTB_CF_TOKEN:-}" ] || [ -z "${CFTB_CHAT_ID:-}" ]; then
    die "No terminal available for prompts. Non-interactive installs require ALL of:
  CFTB_TG_TOKEN, CFTB_CF_TOKEN, CFTB_CHAT_ID   (see README for the full list)"
  fi
fi

# package manager detection (used by the dependency installs below)
PKG=""
if   command -v apt-get >/dev/null 2>&1; then PKG=apt
elif command -v dnf     >/dev/null 2>&1; then PKG=dnf
elif command -v yum     >/dev/null 2>&1; then PKG=yum
elif command -v zypper  >/dev/null 2>&1; then PKG=zypper
elif command -v pacman  >/dev/null 2>&1; then PKG=pacman
fi

# curl — required (also used to fetch jq/cloudflared below). The canonical install is
# `curl | bash` so it's normally already present; this auto-installs it for the
# wget/download-then-run users.
if ! command -v curl >/dev/null 2>&1; then
  say "  installing curl…"
  case "$PKG" in
    apt)    apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq curl ca-certificates >/dev/null 2>&1 ;;
    dnf)    dnf -y -q install curl ca-certificates >/dev/null 2>&1 ;;
    yum)    yum -y -q install curl ca-certificates >/dev/null 2>&1 ;;
    zypper) zypper -q -n install curl ca-certificates >/dev/null 2>&1 ;;
    pacman) pacman -Sy --noconfirm --quiet curl ca-certificates >/dev/null 2>&1 ;;
  esac
  command -v curl >/dev/null 2>&1 || die "curl is required and couldn't be auto-installed. Install curl, then re-run."
fi

case "$(uname -m)" in
  x86_64)         ARCH=amd64 ;;
  aarch64|arm64)  ARCH=arm64 ;;
  armv7l)         ARCH=armhf ;;
  armv6l|armv5*)  ARCH=arm   ;;
  i?86)           ARCH=386   ;;
  *) die "Unsupported architecture: $(uname -m)" ;;
esac

TMPD=$(mktemp -d) || die "mktemp failed."
chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

ok "Linux $(uname -m) ($ARCH), systemd present"

# previous install? load non-secret defaults (values are quoted; sourced in a subshell)
PRIOR_ALLOWED=""; PRIOR_TUNNEL=""; PRIOR_WORKER=""
if [ -f "$STATE_FILE" ]; then
  # shellcheck source=/dev/null
  PRIOR_ALLOWED=$(set +u; unset CFTB_ALLOWED_CHAT_ID; . "$STATE_FILE" 2>/dev/null; printf '%s' "${CFTB_ALLOWED_CHAT_ID:-}")
  # shellcheck source=/dev/null
  PRIOR_TUNNEL=$(set +u;  unset CFTB_TUNNEL_NAME;     . "$STATE_FILE" 2>/dev/null; printf '%s' "${CFTB_TUNNEL_NAME:-}")
  # shellcheck source=/dev/null
  PRIOR_WORKER=$(set +u;  unset CFTB_WORKER_NAME;     . "$STATE_FILE" 2>/dev/null; printf '%s' "${CFTB_WORKER_NAME:-}")
  ok "Found a previous install ($STATE_FILE) — using it for defaults"
fi

# jq — required; install via package manager, else static binary
if ! command -v jq >/dev/null 2>&1; then
  say "  installing jq…"
  case "$PKG" in
    apt)    apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq jq >/dev/null 2>&1 ;;
    dnf)    dnf -y -q install jq >/dev/null 2>&1 ;;
    yum)    yum -y -q install jq >/dev/null 2>&1 ;;
    zypper) zypper -q -n install jq >/dev/null 2>&1 ;;
    pacman) pacman -Sy --noconfirm --quiet jq >/dev/null 2>&1 ;;
  esac
  if ! command -v jq >/dev/null 2>&1; then
    JQ_ARCH=$ARCH; [ "$JQ_ARCH" = 386 ] && JQ_ARCH=i386; [ "$JQ_ARCH" = arm ] && JQ_ARCH=armel
    curl -fsSL "https://github.com/jqlang/jq/releases/latest/download/jq-linux-$JQ_ARCH" \
      -o /usr/local/bin/jq 2>/dev/null && chmod +x /usr/local/bin/jq
  fi
  command -v jq >/dev/null 2>&1 || die "Could not install jq. Install it manually and re-run."
fi
ok "curl + jq available"

# ---------------------------------------------------- [2/8] install cloudflared --
step 2 "Install cloudflared"

if command -v cloudflared >/dev/null 2>&1; then
  ok "cloudflared already installed ($(cloudflared --version 2>/dev/null | head -n1))"
else
  case "$PKG" in
    apt)
      say "  adding Cloudflare apt repository…"
      mkdir -p /usr/share/keyrings && chmod 0755 /usr/share/keyrings
      curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg \
        || die "Failed to fetch the Cloudflare apt signing key."
      echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
        > /etc/apt/sources.list.d/cloudflared.list
      apt-get update -qq >/dev/null 2>&1
      apt-get install -y -qq cloudflared >/dev/null 2>&1
      ;;
    dnf|yum)
      say "  adding Cloudflare rpm repository…"
      curl -fsSL https://pkg.cloudflare.com/cloudflared.repo -o /etc/yum.repos.d/cloudflared.repo \
        || die "Failed to fetch the Cloudflare rpm repo file."
      "$PKG" -y -q install cloudflared >/dev/null 2>&1
      ;;
  esac
  if ! command -v cloudflared >/dev/null 2>&1; then
    say "  installing static binary from GitHub releases…"
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$ARCH" \
      -o /usr/local/bin/cloudflared || die "Failed to download cloudflared binary."
    chmod +x /usr/local/bin/cloudflared
  fi
  command -v cloudflared >/dev/null 2>&1 || die "cloudflared installation failed."
  ok "cloudflared installed ($(cloudflared --version 2>/dev/null | head -n1))"
fi

# ------------------------------------------------------ [3/8] telegram token --
step 3 "Telegram bot"
say "  ${DIM}Create a bot: open Telegram → @BotFather → /newbot → copy the token.${RST}"

TG_TOKEN="${CFTB_TG_TOKEN:-}"
BOT_USERNAME=""
while :; do
  if [ -z "$TG_TOKEN" ]; then
    ask_secret "  Telegram bot token"
    TG_TOKEN=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
  fi
  [ -n "$TG_TOKEN" ] || die "A Telegram bot token is required."
  if ! [[ $TG_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]{30,50}$ ]]; then
    warn "That doesn't look like a bot token (expected <digits>:<35-ish chars>)."
  fi
  ME=$(tgapi getMe)
  if printf '%s' "$ME" | jq -e '.ok == true' >/dev/null 2>&1; then
    BOT_USERNAME=$(printf '%s' "$ME" | jq -r '.result.username')
    ok "Token valid — bot is @$BOT_USERNAME"
    break
  fi
  warn "Telegram rejected that token ($(printf '%s' "$ME" | jq -r '.description // "no response"' 2>/dev/null))."
  [ "$TTY_OK" = 1 ] || die "Invalid CFTB_TG_TOKEN."
  TG_TOKEN=""
done

# --------------------------------------------------- [4/8] cloudflare token --
step 4 "Cloudflare API token + account"
say "  ${DIM}Create ONE token: dash.cloudflare.com → My Profile → API Tokens → Create Token →${RST}"
say "  ${DIM}Custom token with these permissions:${RST}"
say "  ${DIM}    Account · Workers Scripts    · Edit${RST}"
say "  ${DIM}    Account · Cloudflare Tunnel  · Edit${RST}"
say "  ${DIM}    Account · Account Settings   · Read${RST}"
say "  ${DIM}    Zone    · DNS                · Edit   (All zones — or just the zones the bot may manage)${RST}"
say "  ${DIM}    Zone    · Zone               · Read   (same zones)${RST}"

CF_TOKEN="${CFTB_CF_TOKEN:-}"
while :; do
  if [ -z "$CF_TOKEN" ]; then
    ask_secret "  Cloudflare API token"
    CF_TOKEN=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
  fi
  [ -n "$CF_TOKEN" ] || die "A Cloudflare API token is required."
  VER=$(cfapi GET /user/tokens/verify)
  if cf_ok "$VER"; then
    TSTATUS=$(printf '%s' "$VER" | jq -r '.result.status')
    if [ "$TSTATUS" = "active" ]; then ok "Token valid and active"; break; fi
    warn "Token status is '$TSTATUS' (not active)."
  else
    # account-owned tokens may not pass /user/tokens/verify — probe a real call instead
    PROBE=$(cfapi GET "/accounts?per_page=1")
    if cf_ok "$PROBE"; then ok "Token works (account-owned token)"; break; fi
    warn "Cloudflare rejected that token ($(cf_errs "$VER"))."
  fi
  [ "$TTY_OK" = 1 ] || die "Invalid CFTB_CF_TOKEN."
  CF_TOKEN=""
done

# account discovery
ACCOUNT_ID="${CFTB_ACCOUNT_ID:-}"
if [ -z "$ACCOUNT_ID" ]; then
  ACCTS=$(cfapi GET "/accounts?per_page=25")
  N=$(printf '%s' "$ACCTS" | jq -r '.result | length' 2>/dev/null || echo 0)
  if [ "$N" = "1" ]; then
    ACCOUNT_ID=$(printf '%s' "$ACCTS" | jq -r '.result[0].id')
    ok "Account: $(printf '%s' "$ACCTS" | jq -r '.result[0].name') ($ACCOUNT_ID)"
  elif [ "$N" -gt 1 ] 2>/dev/null; then
    [ "$TTY_OK" = 1 ] || die "Multiple Cloudflare accounts visible — set CFTB_ACCOUNT_ID for non-interactive installs."
    say "  Multiple accounts visible to this token:"
    printf '%s' "$ACCTS" | jq -r '.result | to_entries[] | "    \(.key+1)) \(.value.name)  (\(.value.id))"' >&2
    while :; do
      ask "  Pick an account number" "1"
      IDX=$REPLY_VALUE
      if [[ $IDX =~ ^[0-9]+$ ]] && [ "$IDX" -ge 1 ] && [ "$IDX" -le "$N" ]; then
        ACCOUNT_ID=$(printf '%s' "$ACCTS" | jq -r --argjson i "$((IDX-1))" '.result[$i].id // empty')
        [ -n "$ACCOUNT_ID" ] && break
      fi
      warn "Enter a number between 1 and $N."
    done
    ok "Account: $ACCOUNT_ID"
  else
    # token lacks Account Settings:Read → /accounts comes back empty (not an error)
    warn "Couldn't list accounts (token may lack 'Account Settings · Read')."
    say "  ${DIM}Find your Account ID: dash.cloudflare.com → any zone → right sidebar, or the URL:${RST}"
    say "  ${DIM}dash.cloudflare.com/<ACCOUNT_ID>/…${RST}"
    ask "  Cloudflare Account ID"
    ACCOUNT_ID=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
  fi
fi
[[ $ACCOUNT_ID =~ ^[0-9a-f]{32}$ ]] || die "That's not a valid 32-hex-char account id: '$ACCOUNT_ID'"

# sanity: token can see zones (the bot needs Zone:Read + DNS:Edit)
ZONES=$(cfapi GET "/zones?per_page=5&status=active")
ZN=$(printf '%s' "$ZONES" | jq -r '.result | length' 2>/dev/null || echo 0)
if [ "$ZN" = "0" ]; then
  warn "No zones visible to this token. The bot needs at least one domain on this Cloudflare"
  warn "account (with Zone:Read + DNS:Edit) to create public hostnames. Continuing anyway."
else
  ok "$ZN+ zone(s) visible (e.g. $(printf '%s' "$ZONES" | jq -r '.result[0].name'))"
fi

# ------------------------------------------------ [5/8] tunnel + connector --
step 5 "Cloudflare Tunnel + connector"

TUNNEL_NAME="${CFTB_TUNNEL_NAME:-}"
if [ -z "$TUNNEL_NAME" ]; then
  ask "  Tunnel name" "${PRIOR_TUNNEL:-cf-tunnel-bot}"
  TUNNEL_NAME=$REPLY_VALUE
fi
[[ $TUNNEL_NAME =~ ^[A-Za-z0-9._-]{1,100}$ ]] \
  || die "Tunnel name may only contain letters, digits, dot, dash, underscore (no spaces): '$TUNNEL_NAME'"

TUNNEL_ID=""
EXISTING=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel?name=$TUNNEL_NAME&is_deleted=false")
if cf_ok "$EXISTING" && [ "$(printf '%s' "$EXISTING" | jq -r '.result | length')" -ge 1 ] 2>/dev/null; then
  TUNNEL_ID=$(printf '%s' "$EXISTING" | jq -r '.result[0].id')
  warn "A tunnel named '$TUNNEL_NAME' already exists ($TUNNEL_ID)."
  if confirm "  Reuse it?" Y; then
    ok "Reusing tunnel $TUNNEL_ID"
  else
    TUNNEL_ID=""
    ask "  New tunnel name" "cf-tunnel-bot-$(date +%s)"
    TUNNEL_NAME=$REPLY_VALUE
    [[ $TUNNEL_NAME =~ ^[A-Za-z0-9._-]{1,100}$ ]] \
      || die "Tunnel name may only contain letters, digits, dot, dash, underscore (no spaces)."
  fi
fi

if [ -z "$TUNNEL_ID" ]; then
  CREATED=$(cfapi POST "/accounts/$ACCOUNT_ID/cfd_tunnel" \
    "$(jq -nc --arg n "$TUNNEL_NAME" '{name:$n, config_src:"cloudflare"}')")
  cf_ok "$CREATED" || die "Tunnel creation failed: $(cf_errs "$CREATED")
Does the token have 'Account · Cloudflare Tunnel · Edit'?"
  TUNNEL_ID=$(printf '%s' "$CREATED" | jq -r '.result.id')
  TUNNEL_TOKEN=$(printf '%s' "$CREATED" | jq -r '.result.token // empty')
  ok "Tunnel '$TUNNEL_NAME' created ($TUNNEL_ID)"
else
  TUNNEL_TOKEN=""
fi

# connector token (fallback / reuse path)
if [ -z "${TUNNEL_TOKEN:-}" ]; then
  TT=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/token")
  cf_ok "$TT" || die "Couldn't fetch the tunnel connector token: $(cf_errs "$TT")"
  TUNNEL_TOKEN=$(printf '%s' "$TT" | jq -r '.result')
fi
[ -n "$TUNNEL_TOKEN" ] && [ "$TUNNEL_TOKEN" != "null" ] || die "Empty tunnel token."

# initialize ingress with a catch-all — ONLY when we positively know the config
# is empty (a failed GET here must never lead to overwriting live routes)
CFG=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations")
if cf_ok "$CFG"; then
  HAS_INGRESS=$(printf '%s' "$CFG" | jq -r '.result.config.ingress | length' 2>/dev/null)
  if [ -z "$HAS_INGRESS" ] || [ "$HAS_INGRESS" = "0" ] || [ "$HAS_INGRESS" = "null" ]; then
    INIT=$(cfapi PUT "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" \
      '{"config":{"ingress":[{"service":"http_status:404"}]}}')
    cf_ok "$INIT" || warn "Couldn't initialize tunnel config ($(cf_errs "$INIT")) — the bot will initialize it on first /tunnel."
  fi
else
  warn "Couldn't read the tunnel config — leaving it untouched (the bot initializes it on first /tunnel)."
fi

# install the systemd connector service
if [ -f /etc/systemd/system/cloudflared.service ]; then
  warn "A cloudflared service is already installed on this machine."
  if [ "$TTY_OK" != 1 ] && [ "${CFTB_REPLACE_CONNECTOR:-0}" != 1 ]; then
    die "Refusing to replace an existing cloudflared service non-interactively.
Re-run with a terminal, or set CFTB_REPLACE_CONNECTOR=1 to allow it."
  fi
  if confirm "  Replace it so this machine serves tunnel '$TUNNEL_NAME'?" Y; then
    cloudflared service uninstall >/dev/null 2>&1 || true
    systemctl disable --now cloudflared >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/cloudflared.service \
          /etc/systemd/system/cloudflared-update.service \
          /etc/systemd/system/cloudflared-update.timer
    systemctl daemon-reload
  else
    die "Keeping the existing cloudflared service — can't attach this tunnel. Re-run when ready."
  fi
fi

say "  installing connector service…"
# umask 077: the unit file embeds the tunnel token — never world-readable, even briefly
if ! (umask 077; cloudflared service install --no-update-service "$TUNNEL_TOKEN" >/dev/null 2>&1); then
  # older cloudflared builds lack --no-update-service
  (umask 077; cloudflared service install "$TUNNEL_TOKEN" >/dev/null 2>&1) \
    || die "cloudflared service install failed. Try manually: cloudflared service install <token>"
fi
chmod 600 /etc/systemd/system/cloudflared.service 2>/dev/null || true
systemctl enable cloudflared >/dev/null 2>&1 || true

# wait for the connector to register
say "  waiting for the tunnel to come up…"
TSTATE=""
for _ in $(seq 1 12); do
  sleep 5
  TSTATE=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID" | jq -r '.result.status // "?"' 2>/dev/null)
  [ "$TSTATE" = "healthy" ] && break
done
if [ "$TSTATE" = "healthy" ]; then
  ok "Tunnel is healthy — connector registered"
else
  warn "Tunnel status: ${TSTATE:-unknown} (service: $(systemctl is-active cloudflared 2>/dev/null))."
  warn "It usually turns healthy within a minute; check: journalctl -u cloudflared -n 30"
fi

# --------------------------------------------- [6/8] who may drive the bot --
step 6 "Who may drive the bot (Telegram allowlist)"

ALLOWED_CHAT_ID="${CFTB_CHAT_ID:-}"

# re-run: keep the existing allowlist by default, offer to append
if [ -z "$ALLOWED_CHAT_ID" ] && [ -n "$PRIOR_ALLOWED" ]; then
  ok "Existing allowlist: $PRIOR_ALLOWED"
  if ! confirm "  Add another chat/group id to it?" N; then
    ALLOWED_CHAT_ID=$PRIOR_ALLOWED
  fi
fi

if [ -z "$ALLOWED_CHAT_ID" ]; then
  # this path is interactive-only (no-TTY installs were required to set CFTB_CHAT_ID in step 1)
  [ "$TTY_OK" = 1 ] || die "CFTB_CHAT_ID is required for non-interactive installs."
  # getUpdates conflicts with an active webhook → clear it for the discovery window
  tgapi deleteWebhook -d drop_pending_updates=false >/dev/null
  say "  ${BOLD}Open Telegram and send any message (e.g. /start) to @$BOT_USERNAME now.${RST}"
  say "  ${DIM}From a group: add the bot to the group and send /chatid@$BOT_USERNAME there.${RST}"
  say "  ${DIM}I'll detect the chat id automatically (waiting up to ~2 minutes)…${RST}"
  NEW_ID=""; OFFSET="-1"
  for _ in $(seq 1 4); do
    UPD=$(tgapi getUpdates -d "offset=$OFFSET" -d timeout=45)
    # advance past everything we've seen, so a declined chat isn't re-detected
    UPDID=$(printf '%s' "$UPD" | jq -r '.result // [] | last | .update_id // empty' 2>/dev/null)
    [ -n "$UPDID" ] && OFFSET=$((UPDID + 1))
    FOUND=$(printf '%s' "$UPD" | jq -r '
      .result // [] | map(select(.message)) | last |
      if . == null then empty
      else "\(.message.chat.id)\t\(.message.chat.type)\t\(.message.from.first_name // "?")\t\(.message.from.username // "-")"
      end' 2>/dev/null)
    if [ -n "$FOUND" ]; then
      IFS=$'\t' read -r D_ID D_TYPE D_NAME D_USER <<< "$FOUND"
      say "  Detected: chat ${BOLD}$D_ID${RST} (${D_TYPE}) from ${D_NAME} (@${D_USER})"
      if confirm "  Allow this chat to control the bot?" Y; then
        NEW_ID=$D_ID
        break
      fi
      say "  ${DIM}OK — waiting for a different chat…${RST}"
    fi
  done
  if [ -z "$NEW_ID" ]; then
    warn "No chat confirmed."
    say "  ${DIM}Get your numeric id from @userinfobot, or a group's id via the bot's /chatid later.${RST}"
    ask "  Telegram chat/user id(s), comma-separated"
    NEW_ID=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
  fi
  ALLOWED_CHAT_ID=$(merge_ids "$PRIOR_ALLOWED" "$NEW_ID")
fi

[[ $ALLOWED_CHAT_ID =~ ^-?[0-9]+(,-?[0-9]+)*$ ]] || die "Allowlist must be comma-separated numeric ids (got: '$ALLOWED_CHAT_ID')."
ok "Allowlist: $ALLOWED_CHAT_ID"

# --------------------------------------------------- [7/8] deploy the worker --
step 7 "Deploy the bot (Cloudflare Worker)"

# 7a. account-level workers.dev subdomain
SUBRESP=$(cfapi GET "/accounts/$ACCOUNT_ID/workers/subdomain")
SUB=$(printf '%s' "$SUBRESP" | jq -r '.result.subdomain // empty' 2>/dev/null)
if [ -z "$SUB" ]; then
  SUBERR=$(printf '%s' "$SUBRESP" | jq -r '.errors[0].code // empty' 2>/dev/null)
  # only "not found" (10007) means the account truly has none — anything else is a real
  # error, and registering blindly could RENAME an existing subdomain
  [ "$SUBERR" = "10007" ] || die "Couldn't query the workers.dev subdomain: $(cf_errs "$SUBRESP")"
  say "  Your account has no workers.dev subdomain yet — registering one (it's free)."
  DEFAULT_SUB=$(printf '%s' "${CFTB_SUBDOMAIN:-cftb-${ACCOUNT_ID:0:8}}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-')
  while :; do
    ask "  workers.dev subdomain name" "$DEFAULT_SUB"
    WANT=$(printf '%s' "$REPLY_VALUE" | tr '[:upper:]' '[:lower:]')
    if ! [[ $WANT =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
      warn "Use lowercase letters, digits, hyphens (no leading/trailing hyphen, max 63)."
      [ "$TTY_OK" = 1 ] || die "Invalid CFTB_SUBDOMAIN."
      continue
    fi
    REG=$(cfapi PUT "/accounts/$ACCOUNT_ID/workers/subdomain" \
      "$(jq -nc --arg s "$WANT" '{subdomain:$s}')")
    if cf_ok "$REG"; then SUB=$WANT; ok "Registered ${SUB}.workers.dev"; break; fi
    warn "Couldn't register '$WANT' ($(cf_errs "$REG")) — try another name."
    [ "$TTY_OK" = 1 ] || die "Subdomain registration failed."
    DEFAULT_SUB="$WANT-$((RANDOM % 1000))"
  done
else
  ok "workers.dev subdomain: $SUB"
fi

# 7b. worker name
WORKER_NAME="${CFTB_WORKER_NAME:-}"
if [ -z "$WORKER_NAME" ]; then
  ask "  Worker name" "${PRIOR_WORKER:-cf-tunnel-bot}"
  WORKER_NAME=$REPLY_VALUE
fi
[[ $WORKER_NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || die "Worker name must be lowercase letters/digits/hyphens (max 63, no leading/trailing hyphen)."

# 7c. worker source: local checkout, else download from the repo
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/worker.js" ]; then
  WORKER_SRC="$(dirname "${BASH_SOURCE[0]}")/worker.js"
  ok "Using local worker.js"
else
  curl -fsSL "$REPO_RAW/worker.js" -o "$TMPD/worker.js" \
    || die "Couldn't download worker.js from $REPO_RAW"
  WORKER_SRC="$TMPD/worker.js"
  ok "Fetched worker.js"
fi

# 7d. webhook secret (charset per Telegram: A-Za-z0-9_- ; hex is safely inside it)
if command -v openssl >/dev/null 2>&1; then
  WEBHOOK_SECRET=$(openssl rand -hex 32)
else
  WEBHOOK_SECRET=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
fi

# 7e. upload (multipart). metadata goes via a file — it contains all three secrets,
#     which reach jq via its environment ($ENV), never via argv (/proc-visible).
#     keep_bindings preserves secrets across re-runs.
CFTB_J_TG="$TG_TOKEN" CFTB_J_CF="$CF_TOKEN" CFTB_J_SEC="$WEBHOOK_SECRET" \
jq -nc \
  --arg acct "$ACCOUNT_ID" --arg tid "$TUNNEL_ID" --arg chat "$ALLOWED_CHAT_ID" \
  --arg cd "$COMPAT_DATE" \
  '{main_module: "worker.js",
    compatibility_date: $cd,
    bindings: [
      {type:"plain_text",  name:"ACCOUNT_ID",        text:$acct},
      {type:"plain_text",  name:"TUNNEL_ID",         text:$tid},
      {type:"plain_text",  name:"ALLOWED_CHAT_ID",   text:$chat},
      {type:"secret_text", name:"TG_TOKEN",          text:$ENV.CFTB_J_TG},
      {type:"secret_text", name:"CF_TOKEN",          text:$ENV.CFTB_J_CF},
      {type:"secret_text", name:"TG_WEBHOOK_SECRET", text:$ENV.CFTB_J_SEC}
    ],
    keep_bindings: ["secret_text","secret_key"]}' > "$TMPD/metadata.json"

cf_hdr
UP=$(curl -sS --max-time 120 -X PUT \
  "$CF_API/accounts/$ACCOUNT_ID/workers/scripts/$WORKER_NAME" \
  -K "$TMPD/cf.hdr" \
  -F "metadata=<$TMPD/metadata.json;type=application/json" \
  -F "worker.js=@$WORKER_SRC;type=application/javascript+module" 2>/dev/null)
cf_ok "$UP" || die "Worker upload failed: $(cf_errs "$UP")
Does the token have 'Account · Workers Scripts · Edit'?"
ok "Worker '$WORKER_NAME' deployed"

# 7f. enable the workers.dev route (API uploads default to disabled)
EN=$(cfapi POST "/accounts/$ACCOUNT_ID/workers/scripts/$WORKER_NAME/subdomain" \
  '{"enabled":true,"previews_enabled":false}')
cf_ok "$EN" || die "Couldn't enable the workers.dev route: $(cf_errs "$EN")"
WORKER_URL="https://${WORKER_NAME}.${SUB}.workers.dev"
ok "Route enabled: $WORKER_URL"

# ----------------------------------------------------- [8/8] wire telegram --
step 8 "Connect Telegram → Worker"

# webhook first (Telegram doesn't require the URL to be live yet) — this keeps the
# bot's downtime on re-runs to seconds
TGAPI_EXTRA_CONF="data = \"secret_token=$WEBHOOK_SECRET\""
SW=$(tgapi setWebhook \
  -d "url=$WORKER_URL" \
  --data-urlencode 'allowed_updates=["message","edited_message"]' \
  -d drop_pending_updates=true)
TGAPI_EXTRA_CONF=""
printf '%s' "$SW" | jq -e '.ok == true' >/dev/null 2>&1 \
  || die "setWebhook failed: $(printf '%s' "$SW" | jq -r '.description // "no response"')"

WHURL=$(tgapi getWebhookInfo | jq -r '.result.url // empty')
[ "$WHURL" = "$WORKER_URL" ] || warn "Webhook URL mismatch (got '$WHURL')."
ok "Webhook set"

# register command menu (autocomplete in Telegram clients)
tgapi setMyCommands --data-urlencode 'commands=[
  {"command":"tunnel","description":"Expose a port: /tunnel <port> <hostname>"},
  {"command":"untunnel","description":"Remove a route: /untunnel <hostname>"},
  {"command":"list","description":"Show active routes"},
  {"command":"zones","description":"Domains the bot can manage"},
  {"command":"status","description":"Tunnel status"},
  {"command":"chatid","description":"Show this chat'"'"'s id"},
  {"command":"help","description":"Help"}]' >/dev/null 2>&1 || true

# wait for the workers.dev URL (fresh DNS can take minutes; webhook already points there)
say "  waiting for $WORKER_URL to answer…"
LIVE=0; HTTP=""
for _ in $(seq 1 30); do
  HTTP=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$WORKER_URL" 2>/dev/null)
  if [ "$HTTP" = "200" ]; then LIVE=1; break; fi
  sleep 6
done
if [ "$LIVE" = 1 ]; then ok "Worker live at $WORKER_URL"
else warn "Worker not confirmed live yet (last HTTP: ${HTTP:-none}) — fresh workers.dev DNS can take a few minutes; the webhook is already in place."
fi

# save non-secret state for uninstall / future re-runs (values single-quoted; all
# inputs above were validated against quote-free charsets)
mkdir -p "$STATE_DIR"
cat > "$STATE_FILE" <<EOF
# cf-tunnel-bot install state ($(date -u +%Y-%m-%dT%H:%M:%SZ)) — no secrets stored here
CFTB_ACCOUNT_ID='$ACCOUNT_ID'
CFTB_TUNNEL_ID='$TUNNEL_ID'
CFTB_TUNNEL_NAME='$TUNNEL_NAME'
CFTB_WORKER_NAME='$WORKER_NAME'
CFTB_WORKERS_SUBDOMAIN='$SUB'
CFTB_WORKER_URL='$WORKER_URL'
CFTB_ALLOWED_CHAT_ID='$ALLOWED_CHAT_ID'
CFTB_BOT_USERNAME='$BOT_USERNAME'
EOF
chmod 600 "$STATE_FILE"

# friendly proof-of-life straight to the owner's chat
FIRST_ID=${ALLOWED_CHAT_ID%%,*}
tgapi sendMessage \
  -d "chat_id=$FIRST_ID" \
  --data-urlencode "text=✅ cf-tunnel-bot is installed on $(hostname). Try /help — then expose something with /tunnel <port> <hostname>." \
  >/dev/null 2>&1 || true

say ""
say "${GRN}${BOLD}  ── Install complete ──${RST}"
say ""
say "  Bot:        ${BOLD}@$BOT_USERNAME${RST}"
say "  Worker:     $WORKER_URL"
say "  Tunnel:     $TUNNEL_NAME ($TUNNEL_ID)"
say "  Allowlist:  $ALLOWED_CHAT_ID"
say "  State:      $STATE_FILE"
say ""
say "  ${BOLD}Try it now — message @$BOT_USERNAME:${RST}"
say "      /zones                       ${DIM}# domains the bot can use${RST}"
say "      /tunnel 3000 app.yourdomain.com"
say "      /list   /untunnel <host>   /status   /help"
say ""
say "  ${DIM}Add a group later: add the bot to the group, send /chatid@$BOT_USERNAME there,${RST}"
say "  ${DIM}then re-run this installer — it keeps the current allowlist and asks whether to${RST}"
say "  ${DIM}append the new id.${RST}"
say "  ${DIM}Uninstall: curl -fsSL $REPO_RAW/uninstall.sh | sudo bash${RST}"
say ""
