// PocketMac TURN credential Worker.
//
// Mints short-lived Cloudflare Realtime TURN credentials so the long-term TURN
// key stays on Cloudflare and never ships inside the apps.
//
// Secrets (set with `npx wrangler secret put <NAME>`):
//   TURN_KEY_ID         Cloudflare Realtime TURN key ID
//   TURN_KEY_API_TOKEN  API token for that TURN key
//   APP_TOKEN           Shared token the PocketMac apps send as a bearer token
// Vars (wrangler.toml):
//   CREDENTIAL_TTL      Credential lifetime in seconds (default 43200, max 172800)
// Bindings (optional):
//   RATE_LIMITER        Workers rate-limiting binding, keyed per device

const CLOUDFLARE_API = "https://rtc.live.cloudflare.com/v1/turn/keys";
const DEFAULT_TTL = 43200;
const MAX_TTL = 172800;

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  });
}

async function constantTimeEqual(a, b) {
  const encoder = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(a)),
    crypto.subtle.digest("SHA-256", encoder.encode(b)),
  ]);
  const x = new Uint8Array(ha);
  const y = new Uint8Array(hb);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

export function credentialTTL(env) {
  const parsed = Number.parseInt(env.CREDENTIAL_TTL ?? "", 10);
  if (!Number.isFinite(parsed) || parsed <= 0) return DEFAULT_TTL;
  return Math.min(parsed, MAX_TTL);
}

// Port 53 is commonly blocked and only slows down ICE gathering.
export function filterIceServers(iceServers) {
  return iceServers
    .map((server) => {
      const urls = (Array.isArray(server.urls) ? server.urls : [server.urls]).filter(
        (url) => !/:53(\?|$)/.test(url),
      );
      return { ...server, urls };
    })
    .filter((server) => server.urls.length > 0);
}

export async function handle(request, env) {
  const url = new URL(request.url);
  if (url.pathname !== "/turn-credentials") return json({ error: "not found" }, 404);
  if (request.method !== "POST" && request.method !== "GET") return json({ error: "method not allowed" }, 405);

  if (!env.TURN_KEY_ID || !env.TURN_KEY_API_TOKEN || !env.APP_TOKEN) {
    return json({ error: "worker is missing TURN_KEY_ID, TURN_KEY_API_TOKEN or APP_TOKEN" }, 500);
  }

  const header = request.headers.get("authorization") ?? "";
  const token = header.startsWith("Bearer ") ? header.slice(7) : "";
  if (!token || !(await constantTimeEqual(token, env.APP_TOKEN))) {
    return json({ error: "unauthorized" }, 401);
  }

  if (env.RATE_LIMITER) {
    const device = request.headers.get("x-pocketmac-device") || request.headers.get("cf-connecting-ip") || "unknown";
    const { success } = await env.RATE_LIMITER.limit({ key: device });
    if (!success) return json({ error: "rate limited" }, 429);
  }

  const ttl = credentialTTL(env);
  const upstream = await fetch(`${CLOUDFLARE_API}/${env.TURN_KEY_ID}/credentials/generate-ice-servers`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${env.TURN_KEY_API_TOKEN}`,
      "content-type": "application/json",
    },
    body: JSON.stringify({ ttl }),
  });
  if (!upstream.ok) {
    return json({ error: `cloudflare returned ${upstream.status}` }, 502);
  }
  const body = await upstream.json();
  if (!Array.isArray(body.iceServers)) {
    return json({ error: "unexpected response from cloudflare" }, 502);
  }

  return json({
    iceServers: filterIceServers(body.iceServers),
    ttl,
    expiresAt: new Date(Date.now() + ttl * 1000).toISOString(),
  });
}

export default {
  fetch: handle,
};
