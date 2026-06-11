#!/usr/bin/env bash
#
# cf-tunnel-bot uninstaller
# https://github.com/alkaneXD/cf-tunnel-bot
#
# Removes (each step asks first; steps are independent):
#   1. The Telegram webhook (the bot stops responding)        — needs the bot token
#   2. The local cloudflared service on this machine          — needs nothing
#   3. Cloud resources: the Worker, the bot's tunnel routes
#      + their DNS records, and the tunnel itself             — needs the CF API token
#   4. Local state (/etc/cf-tunnel-bot)
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main/uninstall.sh | sudo bash
#
# Tokens are asked interactively and never stored.
#
# MIT License — (c) 2026 alkaneXD

set -u -o pipefail

CF_API="https://api.cloudflare.com/client/v4"
STATE_FILE="/etc/cf-tunnel-bot/state.env"

if [ -t 2 ]; then
  BOLD=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; RST=$'\e[0m'
else BOLD=""; DIM=""; RED=""; GRN=""; YLW=""; RST=""; fi
say()  { printf '%s\n' "$*" >&2; }
ok()   { say "  ${GRN}✓${RST} $*"; }
warn() { say "  ${YLW}!${RST} $*"; }
die()  { say ""; say "${RED}✗ ERROR:${RST} $*"; exit 1; }

# actually OPEN /dev/tty — [ -r /dev/tty ] passes on headless hosts where open() ENXIOs
TTY_OK=0
if ( : </dev/tty >/dev/tty ) 2>/dev/null; then TTY_OK=1; fi

ask() { local p=$1 d=${2:-}; REPLY_VALUE=""
  if [ "$TTY_OK" = 1 ]; then
    if [ -n "$d" ]; then printf '%s [%s]: ' "$p" "$d" > /dev/tty; else printf '%s: ' "$p" > /dev/tty; fi
    IFS= read -r REPLY_VALUE < /dev/tty || true
  fi; [ -n "$REPLY_VALUE" ] || REPLY_VALUE=$d; }
ask_secret() { REPLY_VALUE=""; [ "$TTY_OK" = 1 ] || return 0
  printf '%s: ' "$1" > /dev/tty; IFS= read -rs REPLY_VALUE < /dev/tty || true; printf '\n' > /dev/tty; }
confirm() { local p=$1 d=${2:-Y} a
  if [ "$TTY_OK" != 1 ]; then [ "$d" = Y ]; return; fi
  if [ "$d" = Y ]; then printf '%s [Y/n]: ' "$p" > /dev/tty; else printf '%s [y/N]: ' "$p" > /dev/tty; fi
  IFS= read -r a < /dev/tty || true; a=${a:-$d}; [[ $a =~ ^[Yy] ]]; }

# secrets travel via curl config files in a root-only tmpdir — never in argv
cf_hdr() { printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" > "$TMPD/cf.hdr"; }
cfapi() { local m=$1 p=$2 b=${3:-} out code
  cf_hdr
  local args=(-sS --max-time 60 -X "$m" "$CF_API$p" -K "$TMPD/cf.hdr")
  [ -n "$b" ] && args+=(-H "Content-Type: application/json" --data "$b")
  for _ in 1 2 3; do
    out=$(curl "${args[@]}" -w $'\n%{http_code}' 2>/dev/null) || { sleep 3; continue; }
    code=${out##*$'\n'}; out=${out%$'\n'*}
    [ "$code" = "429" ] && { sleep 20; continue; }
    printf '%s' "$out"; return 0
  done; printf '%s' "${out:-}"; }
cf_errs() { printf '%s' "$1" | jq -r '[.errors[]? | "\(.code // "?"): \(.message // "?")"] | join("; ")' 2>/dev/null; }
cf_ok()   { printf '%s' "$1" | jq -e '.success == true' >/dev/null 2>&1; }

say ""
say "${BOLD}  cf-tunnel-bot uninstaller${RST}"

[ "$(id -u)" = 0 ] || die "Run as root (sudo)."
[ "$TTY_OK" = 1 ] || die "This uninstaller is interactive (it removes things) — run it with a terminal."
command -v jq >/dev/null 2>&1 || die "jq is required."
command -v curl >/dev/null 2>&1 || die "curl is required."

TMPD=$(mktemp -d) || die "mktemp failed."
chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

# ----------------------------------------------------------------- state --
if [ -f "$STATE_FILE" ]; then
  # shellcheck source=/dev/null
  . "$STATE_FILE"
  ok "Loaded state from $STATE_FILE"
else
  warn "No state file at $STATE_FILE — I'll ask for whatever I need."
fi
ACCOUNT_ID=${CFTB_ACCOUNT_ID:-}
TUNNEL_ID=${CFTB_TUNNEL_ID:-}
TUNNEL_NAME=${CFTB_TUNNEL_NAME:-cf-tunnel-bot}
WORKER_NAME=${CFTB_WORKER_NAME:-cf-tunnel-bot}
BOT_USERNAME=${CFTB_BOT_USERNAME:-your bot}

# ------------------------------------------------------- 1. telegram webhook --
say ""
if confirm "Remove the Telegram webhook (@$BOT_USERNAME stops responding)?" Y; then
  ask_secret "  Telegram bot token (blank = skip)"
  TG_TOKEN=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
  if [ -n "$TG_TOKEN" ]; then
    printf 'url = "https://api.telegram.org/bot%s/deleteWebhook"\n' "$TG_TOKEN" > "$TMPD/tg.cfg"
    R=$(curl -sS --max-time 30 -K "$TMPD/tg.cfg" -d drop_pending_updates=true 2>/dev/null)
    if printf '%s' "$R" | jq -e '.ok == true' >/dev/null 2>&1; then ok "Webhook removed"
    else warn "deleteWebhook failed: $(printf '%s' "$R" | jq -r '.description // "no response"')"; fi
  else
    warn "Skipped (no token). Remove later: curl https://api.telegram.org/bot<TOKEN>/deleteWebhook"
  fi
fi

# ----------------------------------------- 2. local cloudflared service --
# (before tunnel deletion, so the tunnel's connections drop)
say ""
if [ -f /etc/systemd/system/cloudflared.service ]; then
  if confirm "Remove the local cloudflared service on this machine?" Y; then
    cloudflared service uninstall >/dev/null 2>&1 || true
    systemctl disable --now cloudflared >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/cloudflared.service \
          /etc/systemd/system/cloudflared-update.service \
          /etc/systemd/system/cloudflared-update.timer
    systemctl daemon-reload
    ok "cloudflared service removed (binary kept — remove with your package manager)"
  fi
else
  ok "No local cloudflared service found"
fi

# ----------------------------------------------------- 3. cloud resources --
say ""
CLOUD_OK=1
if confirm "Remove the Cloudflare resources (Worker, tunnel routes, DNS, tunnel)?" Y; then
  [ -n "$ACCOUNT_ID" ] || { ask "  Cloudflare Account ID"; ACCOUNT_ID=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]'); }
  if ! [[ $ACCOUNT_ID =~ ^[0-9a-f]{32}$ ]]; then
    warn "Not a valid 32-hex-char account id — skipping the cloud cleanup."
    CLOUD_OK=0
  fi
  if [ "$CLOUD_OK" = 1 ]; then
    ask_secret "  Cloudflare API token (same scopes as install)"
    CF_TOKEN=$(printf '%s' "$REPLY_VALUE" | tr -d '[:space:]')
    if [ -z "$CF_TOKEN" ]; then
      warn "No token — skipping the cloud cleanup (revoking the token in the dash also disables the bot)."
      CLOUD_OK=0
    fi
  fi
fi
if [ "$CLOUD_OK" = 1 ] && [ -n "${CF_TOKEN:-}" ]; then
  # 3a. the worker
  if confirm "  Delete the Worker '$WORKER_NAME'?" Y; then
    R=$(cfapi DELETE "/accounts/$ACCOUNT_ID/workers/scripts/$WORKER_NAME?force=true")
    if cf_ok "$R"; then ok "Worker deleted"
    else warn "Worker delete failed: $(cf_errs "$R") (already gone?)"; fi
  fi

  # 3b. resolve the tunnel if state didn't have it
  if [ -z "$TUNNEL_ID" ]; then
    ask "  Tunnel name to delete" "$TUNNEL_NAME"
    TUNNEL_NAME=$REPLY_VALUE
    if [[ $TUNNEL_NAME =~ ^[A-Za-z0-9._-]{1,100}$ ]]; then
      T=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel?name=$TUNNEL_NAME&is_deleted=false")
      TUNNEL_ID=$(printf '%s' "$T" | jq -r '.result[0].id // empty' 2>/dev/null)
    else
      warn "Invalid tunnel name — skipping tunnel cleanup."
    fi
  fi

  if [ -n "$TUNNEL_ID" ] && confirm "  Delete tunnel '$TUNNEL_NAME' ($TUNNEL_ID), its routes and DNS records?" Y; then
    # collect the bot's hostnames from the live ingress config
    CFG=$(cfapi GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations")
    if cf_ok "$CFG"; then
      HOSTS=$(printf '%s' "$CFG" | jq -r '.result.config.ingress[]? | .hostname // empty' 2>/dev/null)
    else
      HOSTS=""
      warn "Couldn't read the tunnel's routes ($(cf_errs "$CFG")) — its DNS records may be left behind."
    fi

    # delete each matching CNAME (only records that point at THIS tunnel)
    if [ -n "$HOSTS" ]; then
      ZALL="[]"
      for PG in 1 2 3 4 5 6; do
        ZR=$(cfapi GET "/zones?per_page=50&status=active&page=$PG")
        cf_ok "$ZR" || break
        ZALL=$(printf '%s' "$ZR" | jq -c --argjson a "$ZALL" '$a + .result' 2>/dev/null) || { ZALL="[]"; break; }
        [ "$(printf '%s' "$ZR" | jq -r '.result | length')" -lt 50 ] && break
      done
      while IFS= read -r H; do
        [ -n "$H" ] || continue
        ZID=$(printf '%s' "$ZALL" | jq -r --arg h "$H" '
          [.[] | select(($h == .name) or ($h | endswith("." + .name)))] |
          sort_by(.name | length) | last | .id // empty' 2>/dev/null)
        [ -n "$ZID" ] || { warn "No zone found for $H — skipping its DNS"; continue; }
        REC=$(cfapi GET "/zones/$ZID/dns_records?name.exact=$H")
        RID=$(printf '%s' "$REC" | jq -r --arg c "$TUNNEL_ID.cfargotunnel.com" \
          '.result[]? | select(.type=="CNAME" and .content==$c) | .id' 2>/dev/null | head -n1)
        if [ -n "$RID" ]; then
          D=$(cfapi DELETE "/zones/$ZID/dns_records/$RID")
          if cf_ok "$D"; then ok "DNS removed: $H"; else warn "Couldn't remove DNS for $H: $(cf_errs "$D")"; fi
        fi
      done <<< "$HOSTS"
    fi

    # delete the tunnel (connections can linger a couple of minutes after the
    # connector stops)
    if systemctl is-active cloudflared >/dev/null 2>&1; then
      warn "The local cloudflared service is still running — tunnel deletion may fail until it stops."
    fi
    DELETED=0; R=""
    for _ in $(seq 1 6); do
      R=$(cfapi DELETE "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID")
      if cf_ok "$R"; then DELETED=1; break; fi
      sleep 15
    done
    if [ "$DELETED" = 1 ]; then ok "Tunnel deleted"
    else warn "Tunnel delete still failing: $(cf_errs "$R")
    Connections can take a few minutes to drop. Delete it later in
    Zero Trust → Networks → Tunnels, or re-run this script."
    fi
  elif [ -z "$TUNNEL_ID" ]; then
    warn "Tunnel not found — nothing to delete in the cloud (already removed?)."
  fi
fi

# ---------------------------------------------------------------- 4. state --
say ""
if [ -d /etc/cf-tunnel-bot ] && confirm "Remove local state (/etc/cf-tunnel-bot)?" Y; then
  rm -rf /etc/cf-tunnel-bot
  ok "State removed"
fi

say ""
say "${GRN}${BOLD}  ── Uninstall finished ──${RST}"
say "  ${DIM}Remember to revoke the Cloudflare API token + the @BotFather bot if you no longer need them.${RST}"
say ""
