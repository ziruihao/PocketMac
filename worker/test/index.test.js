import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { credentialTTL, filterIceServers, handle } from "../src/index.js";

const env = { TURN_KEY_ID: "key-id", TURN_KEY_API_TOKEN: "api-token", APP_TOKEN: "app-secret" };
const realFetch = globalThis.fetch;

afterEach(() => {
  globalThis.fetch = realFetch;
});

function request(path = "/turn-credentials", { token = "app-secret", method = "POST", headers = {} } = {}) {
  return new Request(`https://pocketmac-turn.example.workers.dev${path}`, {
    method,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), ...headers },
  });
}

function mockCloudflare(status = 201) {
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    return new Response(
      JSON.stringify({
        iceServers: [
          { urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:53"] },
          {
            urls: [
              "turn:turn.cloudflare.com:3478?transport=udp",
              "turn:turn.cloudflare.com:53?transport=udp",
              "turns:turn.cloudflare.com:443?transport=tcp",
            ],
            username: "u",
            credential: "c",
          },
        ],
      }),
      { status },
    );
  };
  return calls;
}

test("mints credentials with the TURN key and strips port 53", async () => {
  const calls = mockCloudflare();
  const response = await handle(request(), env);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.ttl, 43200);
  assert.deepEqual(body.iceServers[0].urls, ["stun:stun.cloudflare.com:3478"]);
  assert.deepEqual(body.iceServers[1].urls, [
    "turn:turn.cloudflare.com:3478?transport=udp",
    "turns:turn.cloudflare.com:443?transport=tcp",
  ]);
  assert.equal(body.iceServers[1].username, "u");

  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://rtc.live.cloudflare.com/v1/turn/keys/key-id/credentials/generate-ice-servers");
  assert.equal(calls[0].init.headers.authorization, "Bearer api-token");
  assert.deepEqual(JSON.parse(calls[0].init.body), { ttl: 43200 });
});

test("rejects a missing or wrong app token without calling Cloudflare", async () => {
  const calls = mockCloudflare();
  assert.equal((await handle(request("/turn-credentials", { token: "" }), env)).status, 401);
  assert.equal((await handle(request("/turn-credentials", { token: "nope" }), env)).status, 401);
  assert.equal(calls.length, 0);
});

test("unknown paths and methods", async () => {
  mockCloudflare();
  assert.equal((await handle(request("/"), env)).status, 404);
  assert.equal((await handle(request("/turn-credentials", { method: "DELETE" }), env)).status, 405);
});

test("misconfiguration is reported", async () => {
  const response = await handle(request(), { APP_TOKEN: "app-secret" });
  assert.equal(response.status, 500);
});

test("upstream failure maps to 502", async () => {
  mockCloudflare(403);
  assert.equal((await handle(request(), env)).status, 502);
});

test("rate limiter is keyed by device", async () => {
  mockCloudflare();
  const keys = [];
  const limited = {
    ...env,
    RATE_LIMITER: {
      limit: async ({ key }) => {
        keys.push(key);
        return { success: keys.length < 2 };
      },
    },
  };
  const headers = { "x-pocketmac-device": "device-1" };
  assert.equal((await handle(request("/turn-credentials", { headers }), limited)).status, 200);
  assert.equal((await handle(request("/turn-credentials", { headers }), limited)).status, 429);
  assert.deepEqual(keys, ["device-1", "device-1"]);
});

test("TTL parsing and clamping", () => {
  assert.equal(credentialTTL({}), 43200);
  assert.equal(credentialTTL({ CREDENTIAL_TTL: "600" }), 600);
  assert.equal(credentialTTL({ CREDENTIAL_TTL: "999999" }), 172800);
  assert.equal(credentialTTL({ CREDENTIAL_TTL: "abc" }), 43200);
});

test("filterIceServers accepts a single url string", () => {
  assert.deepEqual(filterIceServers([{ urls: "stun:a:53" }, { urls: "stun:a:3478" }]), [{ urls: ["stun:a:3478"] }]);
});
