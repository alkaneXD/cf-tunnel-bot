# cf-tunnel-bot

**Expose any localhost port to the internet with a Telegram message.**

```
You:  /tunnel 3000 app.example.com
Bot:  ✅ https://app.example.com → localhost:3000 (zone example.com)
      Checking origin…
Bot:  🟢 Live — origin responded HTTP 200.
```

No port forwarding. No public IP. No SSH-ing into the box to edit configs. Your machine only makes
*outbound* connections (a [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/)),
and a tiny Telegram bot — running on a **free Cloudflare Worker** — adds and removes routes on command.

```
Telegram ──webhook──▶ Cloudflare Worker (the bot)
                        │  Cloudflare API
                        ├─ add/remove tunnel ingress (applies live, zero downtime)
                        └─ create/delete DNS records (any of your domains)
                                   │
your machine ◀─outbound only─ Cloudflare edge ◀─ https://app.example.com
 (cloudflared)
```

Everything is free: Cloudflare Tunnel, Workers free plan (100k requests/day — a chat bot uses ~nothing), Telegram.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main/install.sh | sudo bash
```

Prefer to read before you run? Same thing, two steps:

```bash
curl -fsSLO https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main/install.sh
less install.sh && sudo bash install.sh
```

Works on any Linux with **systemd** (Debian, Ubuntu, Fedora, RHEL, Arch, openSUSE, Raspberry Pi OS, …;
x86_64 / arm64 / armv7 / armv6 / i386). The only hard requirement is `systemd` + root — `curl` and `jq`
are auto-installed if missing. The installer is interactive and takes about 3 minutes.

### What you need first (3 things)

1. **A domain on Cloudflare** — any domain whose DNS is served by Cloudflare (free plan is fine).
   That's where the bot creates `app.yourdomain.com`-style hostnames.
2. **A Telegram bot token** — message [@BotFather](https://t.me/BotFather) → `/newbot` → copy the token.
3. **A Cloudflare API token** —
   [dash.cloudflare.com](https://dash.cloudflare.com) → My Profile → **API Tokens** → Create Token → *Create Custom Token*:

   | Scope | Permission | Access |
   |---|---|---|
   | Account | **Workers Scripts** | Edit |
   | Account | **Cloudflare Tunnel** | Edit |
   | Account | **Account Settings** | Read |
   | Zone | **DNS** | Edit |
   | Zone | **Zone** | Read |

   For the two Zone permissions you can pick **All zones** (the bot can then use every domain in the
   account) or scope them to specific zones — least privilege, the bot only manages those.
   *(Account Settings·Read is only used to auto-detect your account id — skip it and the installer just
   asks you to paste the id.)*

The installer also registers a free `*.workers.dev` subdomain for your account if it doesn't have one
yet (it asks you for the name).

### What the installer does

1. Installs `cloudflared` (official apt/rpm repo, or static binary on other distros).
2. Validates your tokens against the live APIs before creating or changing anything in your accounts.
3. Creates a **remotely-managed** Cloudflare Tunnel and attaches this machine to it (systemd service).
4. Detects your Telegram chat id automatically — you just message the bot once.
5. Deploys the bot to a Cloudflare Worker **via the raw Cloudflare API** — no Node, no wrangler, nothing
   to install on your machine besides `cloudflared`, `curl` and `jq`.
6. Wires the Telegram webhook (secret-token validated) and sends a ✅ message to your chat.

Your API/bot tokens never appear in process listings or on disk outside a root-only temp dir (the one
exception: the tunnel-scoped connector token passes through `cloudflared`'s own install command line).
State that *is* kept (`/etc/cf-tunnel-bot/state.env`, mode 600) contains ids and names only, no tokens.

## Commands

| Command | What it does |
|---|---|
| `/tunnel <port> <hostname>` | Expose `http://localhost:<port>` at `https://<hostname>`. Zone is auto-detected from the hostname — works across **all** domains the token can see. |
| `/tunnel <port> <hostname> --force` | Same, but replace an existing DNS record that isn't the bot's. |
| `/untunnel <hostname>` | Remove the route + its DNS record. Foreign DNS records are left alone. |
| `/list` | Show active routes. |
| `/zones` | Domains the bot can manage. |
| `/status` | Tunnel status (healthy/down). |
| `/chatid` | Show this chat's id (works for everyone — used to onboard new chats/groups). |
| `/help` | Help. |

After `/tunnel`, the bot health-checks the new URL end-to-end and tells you whether your app actually
answered — not just that the route was created.

### Safety rails

- The bot **refuses to overwrite DNS records it didn't create** (shows you what's there, asks for `--force`).
- `/untunnel` never deletes a DNS record that doesn't point at this bot's tunnel.
- Only chats on the allowlist are obeyed; everyone else is silently ignored (the lone exception is
  `/chatid`, which answers any chat — with nothing but that chat's own id).
- Telegram→Worker traffic is authenticated with a webhook secret header.

## Using it from a group

Anyone in an allowed group can drive the bot:

1. Add the bot to the group.
2. Someone sends `/chatid@YourBot` there — the bot replies with the group's (negative) id.
3. **Re-run the installer.** It detects the previous install, shows the current allowlist, and asks
   whether to **append** another id (it never silently replaces your list). You can also message the
   bot from the group during the detection step and it picks the id up automatically.

> You *can* also edit the `ALLOWED_CHAT_ID` variable in the Cloudflare dash (Workers → your worker →
> Settings → Variables), but note: the next installer re-run rewrites the Worker's variables from its
> own state, so dash-only edits don't survive re-runs. The installer flow is the durable one.

> Telegram privacy mode: in groups, always suffix commands with the bot name (`/tunnel@YourBot …`) —
> or disable privacy mode in @BotFather to let bare `/tunnel` work.

⚠️ Every member of an allowed group can create/remove routes — including `--force`. Only allow groups you trust.

## Re-running the installer

Re-running is the supported way to reconfigure (add allowlist ids, redeploy the Worker, repair the
service). It reuses the existing tunnel, keeps the current allowlist by default, and Worker secrets
survive the re-deploy. You'll re-enter the two tokens (they're never stored). Keep the same Worker
name — entering a different one deploys a second Worker alongside the old. The bot is offline for a
few seconds while the webhook is re-pointed (longer if you use the chat-detection step, which parks
the webhook while it listens) — existing tunnel routes stay up the whole time.

## Non-interactive install

For cloud-init/CI, these three env vars are **required** (no TTY = no prompts):

```bash
sudo CFTB_TG_TOKEN='123456:ABC…' \
     CFTB_CF_TOKEN='cf_token…' \
     CFTB_CHAT_ID='123456789' \
     bash install.sh
```

Optional: `CFTB_ACCOUNT_ID` (required if the token sees several accounts — or none, i.e. it lacks
Account Settings·Read), `CFTB_TUNNEL_NAME`, `CFTB_WORKER_NAME`, `CFTB_SUBDOMAIN`, and
`CFTB_REPLACE_CONNECTOR=1` (without it, a machine that already has a cloudflared service makes the
installer abort rather than silently replace it). Note: an explicit `CFTB_CHAT_ID` **replaces** the
allowlist (it's the authoritative override); include every id you want kept.

> Inline env vars land in your shell history. For anything real, put them in a root-only file and
> `set -a; . /root/cftb.env; set +a` first — or just run the installer interactively (tokens are read
> with echo off and never stored).

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/alkaneXD/cf-tunnel-bot/main/uninstall.sh | sudo bash
```

Interactive (it needs a terminal — it deletes things). Four independent steps, each asks first:
Telegram webhook → local cloudflared service → cloud resources (Worker, routes, DNS, tunnel) → local
state. You can do a local-only cleanup without the API token — and the quickest "kill switch" is simply
revoking the API token in the Cloudflare dash, which disables the bot instantly.

## Security notes

- **The Cloudflare API token is stored as an encrypted Worker secret**; on the machine, only the
  tunnel-scoped connector token exists (inside the systemd unit, mode 600).
- The API token can edit DNS in the zones you scoped it to — treat it like a password. Revoking it in
  the dash instantly disables the bot.
- The Worker URL is public, but it only acts on Telegram POSTs carrying the right
  `X-Telegram-Bot-Api-Secret-Token` header; everything else gets `403`/`ok`.
- Each `/tunnel` exposes one localhost port to the public internet behind Cloudflare. Anything you expose
  should have its own auth (or add [Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/applications/) in front).
- The machine never opens an inbound port; `cloudflared` connects outbound only.

## Limits (free plans)

- Workers free: **100,000 requests/day**, plenty for a chat bot.
- Cloudflare proxies a single request body up to **100 MB** on free zones.
- The bot resolves zones from the first 50 active zones in the account.
- Tunnel ingress applies live (remotely-managed config) — adding/removing a route never restarts
  `cloudflared`, so existing routes stay up.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Bot doesn't reply at all | `curl https://api.telegram.org/bot<TOKEN>/getWebhookInfo` — check `url` is your Worker and `last_error_message`. |
| `/tunnel` says no managed zone | The hostname's domain isn't on this Cloudflare account, or the token lacks Zone Read / DNS Edit for it. Check `/zones`. |
| 🟡 route set but not serving | Fresh DNS — wait a minute. Still down: `/status`, then `journalctl -u cloudflared -n 30` on the machine. |
| ⚠️ origin refused (502/503) | Your app isn't listening on that port, or binds something other than localhost. |
| Tunnel unhealthy after reboot | `systemctl status cloudflared`. The service is enabled at boot by the installer. |
| Worker URL 404/530 right after install | workers.dev DNS can take a few minutes to propagate. The webhook still works once it resolves. |

## How it's built

- `install.sh` — interactive installer. Talks straight to the Cloudflare v4 API: creates the
  remotely-managed tunnel, uploads the Worker (multipart, with `keep_bindings` so secrets survive
  re-deploys), registers/enables the workers.dev route, sets the Telegram webhook.
- `worker.js` — the whole bot, one dependency-free ES module (~200 lines).
- `uninstall.sh` — clean teardown.

PRs welcome. MIT license.
