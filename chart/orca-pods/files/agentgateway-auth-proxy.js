#!/usr/bin/env node
// Vendido de k8s-agentgateway-pocharlies@20734a4647052ed5413be2a7d88286ae39d30270 (clients/agentgateway-auth-proxy.js).
// Patrón de la casa: cada consumidor guarda su copia (hermes helm, openclaw helm). INFRA-1748.
// El shebang va en la línea 1: en otra línea Node lo rechaza (SyntaxError, medido en orca-pods-test).
/*
 * AgentGateway local auth-proxy — runs on each MCP client machine (workstation, x86).
 *
 * MCP clients (Claude Code / Codex / MCPorter) carry only a STATIC auth header, but the prod
 * gateway (JWT strict) needs a fresh Keycloak token, and client_credentials tokens are short-lived
 * (~5 min). This tiny reverse proxy sits in front: the MCP client points at http://127.0.0.1:PORT/<route>,
 * the proxy mints + caches a Keycloak `client_credentials` token (refreshing before expiry), injects
 * `Authorization: Bearer <token>`, and streams the request/response to/from the gateway (SSE-safe).
 *
 * Zero deps (node stdlib). Config via env:
 *   PROXY_PORT              default 8790 (binds 127.0.0.1 only)
 *   GATEWAY_URL            default https://agentgateway-mcp.e-dani.com
 *   KEYCLOAK_TOKEN_URL     default https://auth-next.e-dani.com/realms/edani/protocol/openid-connect/token
 *   KC_CLIENT_ID           default agentgateway-mcp
 *   KC_CLIENT_SECRET       REQUIRED (the agentgateway-mcp client secret)
 *   PROXY_INSECURE_TLS=1   accept the LAN gateway/keycloak TLS without CA validation (like curl -k)
 *
 * Client config then points each MCP at http://127.0.0.1:8790/<route>  (no auth header needed).
 *
 * Per-agent Jira identity (SC-1217): http://127.0.0.1:8790/as/<account>/<route> strips the prefix
 * and sends `x-agent-role: <account>`; the gateway stamps it next to the verified jwt.sub and the
 * atlassian identity sidecar picks that account's credential only if it is bound to the sub.
 * Any client-supplied x-agent-role is dropped first. Then (SC-1237 A6):
 *   - the flat route /atlassian (no /as/ prefix) IS Dani's: it sends `x-agent-role: dani`;
 *   - /as/dani/... is refused here with a 403 (Dani's account is reachable only by the flat route);
 *   - every other route without a prefix goes with no x-agent-role at all.
 * /chat-atlassian is not touched (it is Open WebUI's route, never proxied with a role).
 */
const http = require("http");
const https = require("https");
const { URL } = require("url");

const PORT = parseInt(process.env.PROXY_PORT || "8790", 10);
const GATEWAY = new URL(process.env.GATEWAY_URL || "https://agentgateway-mcp.e-dani.com");
const TOKEN_URL = new URL(process.env.KEYCLOAK_TOKEN_URL || "https://auth-next.e-dani.com/realms/edani/protocol/openid-connect/token");
const CLIENT_ID = process.env.KC_CLIENT_ID || "agentgateway-mcp";
const CLIENT_SECRET = process.env.KC_CLIENT_SECRET || "";
const INSECURE = process.env.PROXY_INSECURE_TLS === "1";


let cachedToken = null;
let tokenExpMs = 0;
let inflight = null;

function mintToken() {
  return new Promise((resolve, reject) => {
    const body = new URLSearchParams({
      grant_type: "client_credentials",
      client_id: CLIENT_ID,
      client_secret: CLIENT_SECRET,
    }).toString();
    const lib = TOKEN_URL.protocol === "https:" ? https : http;
    const req = lib.request(
      {
        hostname: TOKEN_URL.hostname,
        port: TOKEN_URL.port || (TOKEN_URL.protocol === "https:" ? 443 : 80),
        path: TOKEN_URL.pathname + TOKEN_URL.search,
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          "content-length": Buffer.byteLength(body),
        },
        rejectUnauthorized: !INSECURE,
        timeout: 15000,
      },
      (res) => {
        let d = "";
        res.on("data", (c) => (d += c));
        res.on("end", () => {
          try {
            const j = JSON.parse(d);
            if (!j.access_token) return reject(new Error("no access_token: " + d.slice(0, 200)));
            cachedToken = j.access_token;
            // refresh 60s before expiry
            tokenExpMs = Date.now() + Math.max(30, (j.expires_in || 300) - 60) * 1000;
            resolve(cachedToken);
          } catch (e) {
            reject(new Error("token parse: " + e.message + " body=" + d.slice(0, 200)));
          }
        });
      }
    );
    req.on("timeout", () => req.destroy(new Error("token request timed out")));
    req.on("error", reject);
    req.write(body);
    req.end();
  });
}

async function getToken() {
  if (cachedToken && Date.now() < tokenExpMs) return cachedToken;
  if (!inflight) inflight = mintToken().finally(() => (inflight = null));
  return inflight;
}

// Decide the upstream path and the x-agent-role for a request URL (pure; unit-tested).
//   /as/<account>/<rest>  -> path <rest>, role <account>; /as/dani/ is refused (deny)
//   /atlassian, /atlassian/..., /atlassian?...  -> role "dani" (the flat route is Dani's)
//   anything else  -> no role
function routeFor(url) {
  const as = /^\/as\/([a-z][a-z0-9-]{0,31})(\/.*)$/.exec(url);
  if (as) {
    if (as[1] === "dani") return { deny: "/as/dani/ is refused; Dani's account is the flat /atlassian route" };
    return { path: as[2], role: as[1] };
  }
  if (url === "/atlassian" || url.startsWith("/atlassian/") || url.startsWith("/atlassian?")) {
    return { path: url, role: "dani" };
  }
  return { path: url, role: null };
}

const server = http.createServer(async (creq, cres) => {
  // local health check
  if (creq.method === "GET" && (creq.url === "/healthz" || creq.url === "/")) {
    cres.writeHead(200, { "content-type": "text/plain" });
    return cres.end("agentgateway-auth-proxy ok\n");
  }
  let token;
  try {
    token = await getToken();
  } catch (e) {
    cres.writeHead(500, { "content-type": "text/plain" });
    return cres.end("auth-proxy token error: " + e.message + "\n");
  }
  const headers = { ...creq.headers, authorization: "Bearer " + token, host: GATEWAY.host };
  delete headers["x-agent-role"];
  const r = routeFor(creq.url);
  if (r.deny) {
    cres.writeHead(403, { "content-type": "text/plain" });
    return cres.end("auth-proxy: " + r.deny + "\n");
  }
  if (r.role) headers["x-agent-role"] = r.role;
  const path = r.path;
  const lib = GATEWAY.protocol === "https:" ? https : http;
  const preq = lib.request(
    {
      hostname: GATEWAY.hostname,
      port: GATEWAY.port || (GATEWAY.protocol === "https:" ? 443 : 80),
      path,
      method: creq.method,
      headers,
      rejectUnauthorized: !INSECURE,
    },
    (pres) => {
      cres.writeHead(pres.statusCode, pres.headers);
      pres.pipe(cres); // streams SSE / chunked bodies unchanged
    }
  );
  preq.on("error", (e) => {
    if (cres.destroyed) return; // the client is gone (see the close handler below): nobody to tell
    if (!cres.headersSent) cres.writeHead(502, { "content-type": "text/plain" });
    cres.end("auth-proxy upstream error: " + e.message + "\n");
  });
  // SC-2103: a client that goes away takes its upstream request with it. pipe() does not destroy
  // its source when the destination closes, so an abandoned GET/SSE stream (an MCP session whose
  // client died, or one still waiting for its first byte) stayed open to the gateway until the
  // gateway cut it at the token's expiry. Measured 08-10 on the x86: 1876 upstream sockets for
  // 97 local clients, and the atlassian-mcp shim holding ~2.6 new dead streams per minute.
  cres.on("close", () => {
    if (!cres.writableFinished) preq.destroy();
  });
  creq.pipe(preq); // streams the request body
});

module.exports = { routeFor, server };

if (require.main === module) {
  if (!CLIENT_SECRET) {
    console.error("FATAL: KC_CLIENT_SECRET is required");
    process.exit(1);
  }
  server.listen(PORT, "127.0.0.1", () =>
    console.error(
      `agentgateway-auth-proxy → http://127.0.0.1:${PORT}  upstream=${GATEWAY.href}  client=${CLIENT_ID}` +
        (INSECURE ? "  (insecure TLS)" : "")
    )
  );
}
