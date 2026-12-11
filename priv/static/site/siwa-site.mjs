// SIWA by Regents: a site's check, in one file with no dependencies (Node 20 or newer).
//
// Run it as a practice site, with the site's test key in SIWA_SERVER_KEY:
//
//   node siwa-site.mjs 4000
//
// It answers every request at http://localhost:4000 with the agent that signed it.
// In your own server, import `checkAgent` and call it with a standard Request.
// Guide: https://siwa.regents.sh/websites.md
import { createHash, createPublicKey, verify as cryptoVerify } from "node:crypto";
import { realpathSync } from "node:fs";
import { createServer } from "node:http";
import { pathToFileURL } from "node:url";

const SERVICE = process.env.SIWA_BROKER ?? "https://siwa.regents.sh";
const DEFAULT_TIMEOUT_MS = 10_000;
const JWKS_TTL_MS = 600_000;

// The headers an agent signs (plus optional x-siwa-hello-card). Only these go to SIWA;
// the request body never does.
const SIGNED_HEADERS = [
  "x-siwa-signature",
  "x-siwa-signature-input",
  "x-siwa-receipt",
  "x-key-id",
  "x-timestamp",
  "x-agent-wallet-address",
  "x-agent-chain-id",
  "x-siwa-pq-key-id",
  "x-siwa-hello-card",
  "content-digest",
];

let jwksCache = { url: null, keys: null, expiresAtMs: 0 };

/** Clears cached JWKS keys (kept as `clearLeaseCache` for backwards compatibility). */
export function clearLeaseCache() {
  jwksCache = { url: null, keys: null, expiresAtMs: 0 };
}

function decodeBase64UrlJson(segment) {
  try {
    return JSON.parse(Buffer.from(segment, "base64url").toString("utf8"));
  } catch {
    return null;
  }
}

async function fetchJwks(jwksUrl, timeoutMs) {
  const now = Date.now();
  if (jwksCache.keys && jwksCache.url === jwksUrl && now < jwksCache.expiresAtMs) {
    return jwksCache.keys;
  }
  const resp = await fetch(jwksUrl, {
    method: "GET",
    headers: { accept: "application/json" },
    redirect: "manual",
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (resp.status !== 200) return [];
  const body = await resp.json().catch(() => null);
  const keys = Array.isArray(body?.keys) ? body.keys : [];
  jwksCache = { url: jwksUrl, keys, expiresAtMs: now + JWKS_TTL_MS };
  return keys;
}

/**
 * Cryptographically verifies a compact `siwa-hello-card+jws` Ed25519 Hello Card
 * against `/.well-known/jwks.json`, checking signature, expiry, and subject binding.
 * Returns the verified Hello Card claims object, or `null` if invalid/expired/mismatched.
 */
export async function verifyHelloCard(
  cardToken,
  expectedSubject = null,
  { jwksUrl = `${SERVICE}/.well-known/jwks.json`, timeoutMs = DEFAULT_TIMEOUT_MS } = {},
) {
  if (typeof cardToken !== "string") return null;
  const parts = cardToken.trim().split(".");
  if (parts.length !== 3) return null;

  const [hdrB64, payB64, sigB64] = parts;
  const header = decodeBase64UrlJson(hdrB64);
  const payload = decodeBase64UrlJson(payB64);
  if (!header || !payload || header.typ !== "siwa-hello-card+jws" || header.alg !== "EdDSA") {
    return null;
  }

  const required = ["cardId", "subject", "name", "person", "pairedAt", "pairedOn", "issuedAt", "expiresAt"];
  if (!required.every((k) => typeof payload[k] === "string" && payload[k].length > 0)) {
    return null;
  }
  if (expectedSubject && payload.subject.toLowerCase() !== expectedSubject.toLowerCase()) {
    return null;
  }
  const expMs = Date.parse(payload.expiresAt);
  if (!Number.isFinite(expMs) || expMs <= Date.now()) {
    return null;
  }

  let keys;
  try {
    keys = await fetchJwks(jwksUrl, timeoutMs);
  } catch {
    return null;
  }

  const candidates = keys.filter(
    (k) =>
      k?.kty === "OKP" &&
      k?.crv === "Ed25519" &&
      typeof k?.x === "string" &&
      (!header.kid || k.kid === header.kid),
  );
  const signingInput = Buffer.from(`${hdrB64}.${payB64}`, "ascii");
  const sigBytes = Buffer.from(sigB64, "base64url");

  for (const jwk of candidates) {
    try {
      const pubKey = createPublicKey({ key: jwk, format: "jwk" });
      if (cryptoVerify(null, signingInput, pubKey, sigBytes)) {
        return {
          cardId: payload.cardId,
          subject: payload.subject,
          name: payload.name,
          person: payload.person,
          pairedAt: payload.pairedAt,
          pairedOn: payload.pairedOn,
          issuedAt: payload.issuedAt,
          expiresAt: payload.expiresAt,
          alg: header.alg,
        };
      }
    } catch {
      // try next matching key
    }
  }
  return null;
}

const refused = (status, code, message, retryAfter = null) => ({
  refusal: { status, code, message, retryAfter },
});

// Your site's own trouble (its key, proof, billing, cap or limits) and SIWA's. The
// agent learns only that it can try again; the reason stays in your log.
const unavailable = (retryAfter = null) =>
  refused(503, "service_unavailable", "This site cannot check agent requests right now.", retryAfter);

/**
 * Asks SIWA whether an agent signed this exact request for your site.
 *
 * Resolves to `{ agent }`, SIWA's answer about the agent, or to
 * `{ refusal: { status, code, message, retryAfter } }`, ready to send back as it is.
 *
 * Options:
 * - `key`: site server key (`SIWA_SERVER_KEY` unless given)
 * - `host`: public host agents send to, for a server behind a proxy
 * - `readOnly`: ignored by this zero-dependency helper so every request receives full
 *   cryptographic signature verification through `http-verify`. For sub-millisecond
 *   local read caching with full RFC 9421 secp256k1 + ML-DSA-65 cryptographic
 *   verification and denylist sync, use `@regents-ai/siwa-verify` (`sdk/siwa-verify`).
 * - `timeoutMs`: verifier request timeout in milliseconds (default 10000; 1500–2500
 *   recommended for latency-sensitive production APIs).
 */
export async function checkAgent(
  request,
  { key = process.env.SIWA_SERVER_KEY, host, readOnly: _readOnly = false, timeoutMs = DEFAULT_TIMEOUT_MS } = {},
) {
  if (!request.headers.has("x-siwa-signature")) {
    return refused(401, "signature_required", "This needs a signed agent request.");
  }

  const url = new URL(request.url);
  const headers = {};

  for (const name of SIGNED_HEADERS) {
    const value = request.headers.get(name);
    if (value !== null) headers[name] = value;
  }

  const authority = (host ?? url.host).toLowerCase();
  const method = request.method.toUpperCase();
  const body = Buffer.from(await request.clone().arrayBuffer());

  const check = {
    method,
    path: url.pathname + url.search,
    authority,
    headers,
  };

  if (body.length > 0) {
    check.body_digest = `sha-256=:${createHash("sha256").update(body).digest("base64")}:`;
  }

  let answer;

  try {
    answer = await fetch(`${SERVICE}/api/shared/siwa/http-verify`, {
      method: "POST",
      headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
      body: JSON.stringify(check),
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (error) {
    console.error(`SIWA could not be reached: ${error.message}`);
    return unavailable();
  }

  const said = await answer.json().catch(() => null);

  if (answer.status === 200 && said !== null) {
    return { agent: said.data };
  }

  const error = said?.error;

  // Per-site policy or denylist refusal is an agent-facing 403.
  if (
    answer.status === 403 &&
    error?.code &&
    (error.code === "agent_blocked" || error.code.startsWith("site_policy_"))
  ) {
    return {
      refusal: {
        status: 403,
        code: error.code,
        message: error.message,
        ...(error.hint ? { hint: error.hint } : {}),
        retryAfter: null,
      },
    };
  }

  // A 401 or 409 whose code does not begin `site_` is about the agent's own request.
  if ([401, 409].includes(answer.status) && error && !error.code.startsWith("site_")) {
    return {
      refusal: {
        status: 401,
        code: error.code,
        message: error.message,
        ...(error.hint ? { hint: error.hint } : {}),
        retryAfter: null,
      },
    };
  }

  console.error(`SIWA refused this site's check: ${answer.status} ${error?.code}`);
  return unavailable(answer.headers.get("retry-after"));
}

// Run directly: a practice site that answers each request with the agent that signed
// it, and how many times that agent has called since the site started. The path is
// compared resolved, since a folder such as /tmp on a Mac is a link to another;
// importing this module from an extensionless entrypoint (e.g. `node server`) must
// never fail when process.argv[1] does not exist verbatim on disk.
function isMainModule() {
  if (!process.argv[1]) return false;
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return false;
  }
}

if (isMainModule()) {
  const port = Number(process.argv[2]);

  if (!process.env.SIWA_SERVER_KEY || !Number.isInteger(port)) {
    console.error("usage: SIWA_SERVER_KEY=<the site's test key> node siwa-site.mjs <port>");
    process.exit(2);
  }

  const visits = new Map();

  const send = (res, status, body, retryAfter = null) => {
    res.writeHead(status, {
      "content-type": "application/json",
      ...(retryAfter ? { "retry-after": retryAfter } : {}),
    });
    res.end(JSON.stringify(body));
  };

  createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks);

    if (!req.headers.host) {
      return send(res, 400, { error: { code: "bad_request", message: "Host header is required." } });
    }

    let request;

    try {
      request = new Request(`http://${req.headers.host}${req.url}`, {
        method: req.method,
        headers: req.headers,
        body: body.length > 0 ? body : undefined,
      });
    } catch {
      // A GET or HEAD that carries a body, which no agent client sends.
      return send(res, 400, { error: { code: "bad_request", message: "This request cannot be read." } });
    }

    const { agent, refusal } = await checkAgent(request);

    if (refusal) {
      const { status, code, message, retryAfter } = refusal;
      return send(res, status, { error: { code, message } }, retryAfter);
    }

    // `subject` is the caller ID: the same for this agent on every visit.
    const count = (visits.get(agent.subject) ?? 0) + 1;
    visits.set(agent.subject, count);

    send(res, 200, {
      caller: agent.subject,
      wallet: agent.walletAddress,
      visits: count,
      effectivePolicy: agent.effectivePolicy,
      listing: agent.agentRegistration,
      person: agent.agentBook,
      helloCard: agent.helloCard ?? null,
    });
  }).listen(port, "localhost", () => {
    console.log(`practice site at http://localhost:${port}`);
  });
}
