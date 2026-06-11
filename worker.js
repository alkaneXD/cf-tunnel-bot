// cf-tunnel-bot — Telegram bot on a Cloudflare Worker that manages a remotely-managed
// Cloudflare Tunnel. Expose any localhost port on your machine to the internet with a
// single Telegram message — no port forwarding, no restarts, zero downtime for other routes.
//
// Multi-domain: the zone is resolved from the hostname at runtime, so any zone the
// token can manage works (add more domains later with no change). One tunnel serves all.
// Webhook mode. Obeys only ALLOWED_CHAT_ID; validates Telegram's secret header.
// Commands: /tunnel <port> <host>, /untunnel <host>, /list, /zones, /status, /chatid, /help
//
// Bindings (set automatically by install.sh):
//   vars   : ALLOWED_CHAT_ID, ACCOUNT_ID, TUNNEL_ID
//   secrets: TG_TOKEN, TG_WEBHOOK_SECRET, CF_TOKEN
//
// https://github.com/alkaneXD/cf-tunnel-bot — MIT License

const CF = "https://api.cloudflare.com/client/v4";
const CATCH_ALL = { service: "http_status:404" };

export default {
  async fetch(request, env, ctx) {
    if (request.method !== "POST") return new Response("ok");
    if (request.headers.get("X-Telegram-Bot-Api-Secret-Token") !== env.TG_WEBHOOK_SECRET) {
      return new Response("forbidden", { status: 403 });
    }
    let update;
    try { update = await request.json(); } catch { return new Response("ok"); }
    ctx.waitUntil(handle(update, env));   // ack Telegram immediately; work in background
    return new Response("ok");
  },
};

async function handle(update, env) {
  const msg = update.message || update.edited_message;
  if (!msg || !msg.chat) return;
  const text = (msg.text || "").trim();
  if (!text.startsWith("/")) return;
  const parts = text.split(/\s+/);
  const cmd = parts[0].split("@")[0].toLowerCase();
  const args = parts.slice(1);
  // open setup helper: anyone can ask for the current chat's id (reveals only their own chat)
  if (cmd === "/chatid" || cmd === "/id") {
    return tg(env, msg.chat.id, `chat_id: <code>${msg.chat.id}</code>\ntype: ${msg.chat.type}\nyour user_id: <code>${msg.from && msg.from.id}</code>\n\nGive the chat_id to your admin to allow this chat.`);
  }
  // allowlist: comma-separated chat/user ids. A group's chat_id allows everyone in it.
  const allowed = new Set(String(env.ALLOWED_CHAT_ID).split(",").map((s) => s.trim()).filter(Boolean));
  if (!allowed.has(String(msg.chat.id)) && !allowed.has(String(msg.from && msg.from.id))) return;
  try {
    if (cmd === "/tunnel") await cmdTunnel(env, msg.chat.id, args);
    else if (cmd === "/untunnel") await cmdUntunnel(env, msg.chat.id, args);
    else if (cmd === "/list") await cmdList(env, msg.chat.id);
    else if (cmd === "/zones") await cmdZones(env, msg.chat.id);
    else if (cmd === "/status") await cmdStatus(env, msg.chat.id);
    else await tg(env, msg.chat.id, HELP);
  } catch (e) {
    await tg(env, msg.chat.id, "❌ " + (e && e.message ? e.message : e));
  }
}

// ---- telegram ----
async function tg(env, chatId, html) {
  await fetch(`https://api.telegram.org/bot${env.TG_TOKEN}/sendMessage`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ chat_id: chatId, text: html, parse_mode: "HTML", disable_web_page_preview: true }),
  });
}

// ---- cloudflare api ----
async function cf(env, method, path, body) {
  const r = await fetch(CF + path, {
    method,
    headers: { authorization: `Bearer ${env.CF_TOKEN}`, "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const data = await r.json().catch(() => ({}));
  if (!data.success) {
    const errs = (data.errors || []).map((e) => e.message || JSON.stringify(e)).join("; ");
    throw new Error(errs || `HTTP ${r.status}`);
  }
  return data;
}

// resolve which zone a hostname belongs to (longest matching zone name)
async function listZones(env) {
  const d = await cf(env, "GET", "/zones?per_page=50&status=active");
  return d.result || [];
}
function matchZone(zones, host) {
  let best = null;
  for (const z of zones) {
    const n = z.name.toLowerCase();
    if ((host === n || host.endsWith("." + n)) && (!best || n.length > best.name.length)) best = z;
  }
  return best; // {id, name} or null
}

async function getIngress(env) {
  const d = await cf(env, "GET", `/accounts/${env.ACCOUNT_ID}/cfd_tunnel/${env.TUNNEL_ID}/configurations`);
  return (d.result && d.result.config && d.result.config.ingress) || [{ ...CATCH_ALL }];
}
async function putIngress(env, rules) {
  rules = rules.filter((r) => r.hostname);
  rules.push({ ...CATCH_ALL });
  await cf(env, "PUT", `/accounts/${env.ACCOUNT_ID}/cfd_tunnel/${env.TUNNEL_ID}/configurations`, { config: { ingress: rules } });
}
async function dnsGet(env, zoneId, host) {
  const d = await cf(env, "GET", `/zones/${zoneId}/dns_records?name.exact=${encodeURIComponent(host)}`);
  return d.result && d.result[0] ? d.result[0] : null; // full record, or null
}
// "ours" = a proxied CNAME that already points at THIS tunnel — safe to manage
function isOurs(env, rec) {
  return !!rec && rec.type === "CNAME" && rec.content === `${env.TUNNEL_ID}.cfargotunnel.com`;
}
async function dnsUpsert(env, zoneId, host, existing) {
  const body = { type: "CNAME", name: host, content: `${env.TUNNEL_ID}.cfargotunnel.com`, proxied: true, ttl: 1 };
  if (existing && existing.type === "CNAME") {
    await cf(env, "PUT", `/zones/${zoneId}/dns_records/${existing.id}`, body);
  } else if (existing) {
    // can't PUT a CNAME over an A/AAAA/etc; replace it (only reached when ours or forced)
    await cf(env, "DELETE", `/zones/${zoneId}/dns_records/${existing.id}`);
    await cf(env, "POST", `/zones/${zoneId}/dns_records`, body);
  } else {
    await cf(env, "POST", `/zones/${zoneId}/dns_records`, body);
  }
}
async function dnsDelete(env, zoneId, host) {
  const rec = await dnsGet(env, zoneId, host);
  if (!rec) return "none";
  if (!isOurs(env, rec)) return "foreign"; // not our tunnel record — leave it alone
  await cf(env, "DELETE", `/zones/${zoneId}/dns_records/${rec.id}`);
  return "deleted";
}

// ---- helpers ----
function sane(host) { return /\./.test(host) && !/[\s/]/.test(host); }
async function healthCheck(host) {
  let last = 0;
  for (let i = 0; i < 9; i++) {                  // ~27s total; returns early on success
    await new Promise((r) => setTimeout(r, 3000));
    try {
      const r = await fetch("https://" + host, { method: "GET", redirect: "manual", cache: "no-store" });
      last = r.status;
      if (r.status < 500) return r.status;        // app answered (2xx/3xx/4xx)
    } catch (_) { last = 0; }
  }
  return last;
}

// ---- commands ----
async function cmdTunnel(env, chatId, args) {
  const force = ["force", "--force", "-f"].includes(args[args.length - 1]);
  if (force) args = args.slice(0, -1);
  if (args.length !== 2 || !/^\d+$/.test(args[0])) {
    return tg(env, chatId, "Usage: <code>/tunnel &lt;port&gt; &lt;hostname&gt; [--force]</code>\ne.g. <code>/tunnel 3000 app.example.com</code>");
  }
  const port = parseInt(args[0], 10), host = args[1].toLowerCase();
  if (port < 1 || port > 65535) return tg(env, chatId, "Port must be 1–65535.");
  if (!sane(host)) return tg(env, chatId, "Invalid hostname.");
  const zone = matchZone(await listZones(env), host);
  if (!zone) return tg(env, chatId, `No managed zone matches <b>${host}</b>. Try /zones.`);
  const existing = await dnsGet(env, zone.id, host);
  if (existing && !isOurs(env, existing) && !force) {
    return tg(env, chatId, `⛔ <b>${host}</b> already exists — <code>${existing.type} → ${existing.content}</code>${existing.proxied ? " (proxied)" : ""}.\nI won't overwrite it. Pick another name, delete it first, or repeat with <code>--force</code> to replace it.`);
  }
  let rules = (await getIngress(env)).filter((r) => r.hostname !== host);
  rules.push({ hostname: host, service: `http://localhost:${port}`, originRequest: {} });
  await putIngress(env, rules);
  await dnsUpsert(env, zone.id, host, existing);
  const replaced = force && existing && !isOurs(env, existing) ? ` — replaced ${existing.type} → ${existing.content}` : "";
  await tg(env, chatId, `✅ <b>https://${host}</b> → <code>localhost:${port}</code> (zone ${zone.name})${replaced}\nChecking origin…`);
  const status = await healthCheck(host);
  if (status >= 200 && status < 500) await tg(env, chatId, `🟢 Live — origin responded HTTP ${status}.`);
  else if (status >= 521 && status <= 530) await tg(env, chatId, `🟡 Route set — edge isn't serving it yet (HTTP ${status}). Usually just propagation; give it up to a minute, then open https://${host}.`);
  else if (status === 502 || status === 503) await tg(env, chatId, `⚠️ Route set, but the origin refused (HTTP ${status}). Is your app actually listening on :${port}?`);
  else await tg(env, chatId, `⚠️ Route set, but I couldn't confirm yet (${status || "no reply"}). Open https://${host} in a moment.`);
}

async function cmdUntunnel(env, chatId, args) {
  if (args.length !== 1) return tg(env, chatId, "Usage: <code>/untunnel &lt;hostname&gt;</code>");
  const host = args[0].toLowerCase();
  const rules = await getIngress(env);
  const had = rules.some((r) => r.hostname === host);
  await putIngress(env, rules.filter((r) => r.hostname !== host));
  const zone = matchZone(await listZones(env), host);
  const dns = zone ? await dnsDelete(env, zone.id, host) : "none";
  let msg;
  if (dns === "foreign") msg = `🗑️ Removed route for <b>${host}</b> (route:${had ? "✓" : "–"}). Left the DNS alone — it's not a tunnel record I created.`;
  else if (had || dns === "deleted") msg = `🗑️ Removed <b>${host}</b> (route:${had ? "✓" : "–"} dns:${dns === "deleted" ? "✓" : "–"}).`;
  else msg = `Nothing found for <b>${host}</b>.`;
  await tg(env, chatId, msg);
}

async function cmdList(env, chatId) {
  const rules = (await getIngress(env)).filter((r) => r.hostname);
  if (!rules.length) return tg(env, chatId, "No active routes.");
  await tg(env, chatId, "Active routes:\n" + rules.map((r) => `• <b>${r.hostname}</b> → <code>${r.service || ""}</code>`).join("\n"));
}

async function cmdZones(env, chatId) {
  const zones = await listZones(env);
  await tg(env, chatId, zones.length ? "Manageable zones:\n" + zones.map((z) => "• " + z.name).join("\n") : "No zones visible to the token.");
}

async function cmdStatus(env, chatId) {
  const d = await cf(env, "GET", `/accounts/${env.ACCOUNT_ID}/cfd_tunnel/${env.TUNNEL_ID}`);
  const t = d.result || {};
  await tg(env, chatId, `Tunnel <b>${t.name || env.TUNNEL_ID}</b>: <b>${t.status || "?"}</b>`);
}

const HELP = "<b>cf-tunnel-bot</b>\n" +
  "/tunnel &lt;port&gt; &lt;host&gt; [--force] — expose localhost:port\n" +
  "/untunnel &lt;host&gt; — remove route + DNS\n" +
  "/list — active routes\n" +
  "/zones — domains I can manage\n" +
  "/status — tunnel status\n" +
  "/chatid — show this chat's id";
