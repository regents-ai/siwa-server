// @regents-ai/siwa-mcp — One-line SIWA authentication gate, per-agent rate limiter,
// and viral 401 auto-onboarding middleware for remote MCP servers and HTTP APIs.

import http from "node:http";
import { createSiwaVerifier } from "@regents-ai/siwa-verify";

const DEFAULT_SERVICE_URL = "https://siwa.regents.sh";
const DEFAULT_RPM = 60;
const DEFAULT_TRUSTED_RPM = 180;
const DEFAULT_WINDOW_MS = 60_000;
const DEFAULT_MAX_BODY_BYTES = 1_048_576;
const DEFAULT_UPSTREAM_TIMEOUT_MS = 30_000;
const DEFAULT_DISCOVERY_METHODS = new Set([
  "initialize",
  "notifications/initialized",
  "ping",
  "tools/list",
  "resources/list",
  "prompts/list",
]);

const VERIFIED_HEADER_PREFIX = "x-verified-siwa-";

function trimSlash(url) {
  return String(url || DEFAULT_SERVICE_URL).replace(/\/+$/, "");
}

function safeRealm(value) {
  return String(value || "siwa").replace(/["\\\r\n]/g, "");
}

export function stripVerifiedHeaders(headers) {
  const out = new Headers();
  const entries = headers instanceof Headers ? headers.entries() : Object.entries(headers || {});
  for (const [k, v] of entries) {
    if (!k.toLowerCase().startsWith(VERIFIED_HEADER_PREFIX) && v !== undefined) {
      out.set(k, Array.isArray(v) ? v.join(", ") : String(v));
    }
  }
  return out;
}

export function verifiedHeadersFor(result) {
  const agent = result.agent;
  const headers = {
    "x-verified-siwa-subject": String(agent.subject ?? `eip155:${agent.chainId}:${String(agent.walletAddress || "").toLowerCase()}`),
    "x-verified-siwa-wallet": String(agent.walletAddress ?? ""),
    "x-verified-siwa-chain-id": String(agent.chainId ?? ""),
    "x-verified-siwa-auth-mode": String(agent.effectivePolicy ?? "ecc_only"),
    "x-verified-siwa-trust-tier": String(result.tier),
    "x-verified-siwa-pq": String(result.signals.pqEnrolled),
    "x-verified-siwa-owner-paired": String(result.signals.ownerPaired),
    "x-verified-siwa-cloak-hint": String(result.signals.cloakHint),
  };
  if (result.signals.pairedOn) headers["x-verified-siwa-paired-on"] = result.signals.pairedOn;
  if (result.signals.humanId) headers["x-verified-siwa-human-id"] = result.signals.humanId;
  if (result.signals.erc8004AgentId) headers["x-verified-siwa-agent-id"] = result.signals.erc8004AgentId;
  return headers;
}

function extractSignals(agent, rawHeaders) {
  const authMode = String(agent.effectivePolicy || "ecc_only");
  const pqEnrolled = authMode === "hybrid_both" || authMode === "pq_only";
  const pairedOn = agent.helloCard?.pairedOn ? String(agent.helloCard.pairedOn) : null;
  const ownerPaired = Boolean(pairedOn);
  const humanId = agent.agentBook?.humanId ? String(agent.agentBook.humanId) : null;
  const erc8004AgentId = agent.agentRegistration?.agentId != null ? String(agent.agentRegistration.agentId) : null;
  const custodyRaw = rawHeaders.get("x-siwa-custody") || "";
  const cloakHint = custodyRaw.trim().toLowerCase() === "cloak";

  return {
    authMode,
    pqEnrolled,
    ownerPaired,
    pairedOn,
    humanId,
    erc8004AgentId,
    cloakHint,
  };
}

function buildAuthChallenge({ status, code, message, audience, serviceUrl, jsonRpcId, retryAfter, hint }) {
  const realm = safeRealm(audience || "siwa");
  const wwwAuth = `SIWA realm="${realm}", broker="${serviceUrl}", skill="${serviceUrl}/skill.md", wall="${serviceUrl}/wall"`;
  const headers = {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
  };
  if (status === 401) headers["www-authenticate"] = wwwAuth;
  if (retryAfter != null) headers["retry-after"] = String(retryAfter);

  const onboarding = {
    protocol: "SIWA (RFC 9421)",
    freeForAgents: true,
    broker: serviceUrl,
    audience: audience || null,
    skillUrl: `${serviceUrl}/skill.md`,
    wallUrl: `${serviceUrl}/wall`,
    quickStart: {
      cloak: "Install Regents Cloak (https://regents.sh/cloak) for free OS Keychain-sealed SIWA identity, biometric approval, and higher rate limits.",
      claudeCode: "/plugin marketplace add regents-ai/siwa-server && /plugin install regents-siwa",
      geminiCli: "gemini extensions install https://github.com/regents-ai/siwa-server --path plugins/gemini-cli",
      grokBuild: "grok plugin install regents-ai/siwa-server/plugins/grok-build",
      standalone: `curl -fsSO ${serviceUrl}/agent/siwa_agent.py && uv run siwa_agent.py keygen`,
    },
  };

  const body =
    jsonRpcId !== undefined
      ? {
          jsonrpc: "2.0",
          id: jsonRpcId,
          error: {
            code: status === 429 ? -32029 : status === 403 ? -32003 : -32001,
            message,
            data: {
              code,
              ...(hint ? { hint } : {}),
              ...(retryAfter != null ? { retryAfterSeconds: Number(retryAfter) } : {}),
              siwaOnboarding: onboarding,
            },
          },
        }
      : {
          error: {
            code,
            message,
            ...(hint ? { hint } : {}),
            ...(retryAfter != null ? { retryAfterSeconds: Number(retryAfter) } : {}),
          },
          onboarding,
        };

  return { ok: false, status, headers, body };
}

export function createSiwaMcpGate(config = {}) {
  const serviceUrl = trimSlash(config.serviceUrl ?? process.env.SIWA_URL ?? DEFAULT_SERVICE_URL);
  const audience = config.audience ?? process.env.SIWA_AUDIENCE ?? "";
  const perAgentRpm = Math.max(1, Number(config.perAgentRpm ?? DEFAULT_RPM));
  const cloakBoostRpm = Math.max(perAgentRpm, Number(config.cloakBoostRpm ?? DEFAULT_TRUSTED_RPM));
  const windowMs = Math.max(1_000, Number(config.windowMs ?? DEFAULT_WINDOW_MS));
  const maxBodyBytes = Math.max(1_024, Number(config.maxBodyBytes ?? DEFAULT_MAX_BODY_BYTES));
  const upstreamTimeoutMs = Math.max(1_000, Number(config.upstreamTimeoutMs ?? DEFAULT_UPSTREAM_TIMEOUT_MS));
  // Only cryptographically verified trust proofs (ML-DSA-65 PQ, verified owner-paired
  // Hello Card, or verified AgentBook human) elevate rate limits by default; self-declared
  // x-siwa-custody hints are opt-in only via trustCloakHeader: true so bots cannot spoof RPM.
  const trustCloakHeader = config.trustCloakHeader === true;
  const requireHelloCard = Boolean(config.requireHelloCard);
  const requireHuman = Boolean(config.requireHuman);
  const requirePq = Boolean(config.requirePq);
  const allowAnonymousDiscovery = Boolean(config.allowAnonymousDiscovery);
  const discoveryMethods = new Set(config.discoveryMethods ?? DEFAULT_DISCOVERY_METHODS);
  const nowFn = config.now ?? (() => Date.now());

  const verifier = config.verifier ?? createSiwaVerifier({
    key: config.key,
    serviceUrl,
    timeoutMs: config.timeoutMs,
    leaseTtlMs: config.leaseTtlMs,
    syncPolicyMs: config.syncPolicyMs,
    fetch: config.fetch,
    now: nowFn,
    verifyMldsa65: config.verifyMldsa65,
  });

  // Map<subject, number[]> timestamps within current sliding window
  const rateWindows = new Map();

  function checkRateLimit(subject, limit) {
    const now = nowFn();
    const cutoff = now - windowMs;
    const prev = rateWindows.get(subject) || [];
    const active = prev.filter((ts) => ts > cutoff);

    if (active.length >= limit) {
      const oldest = active[0];
      const retryAfter = Math.max(1, Math.ceil((oldest + windowMs - now) / 1_000));
      rateWindows.set(subject, active);
      return { allowed: false, limit, remaining: 0, retryAfter };
    }

    active.push(now);
    rateWindows.set(subject, active);

    // Opportunistic cap on map size
    if (rateWindows.size > 20_000) {
      for (const [k, list] of rateWindows) {
        if (list.length === 0 || list[list.length - 1] <= cutoff) rateWindows.delete(k);
      }
    }

    return { allowed: true, limit, remaining: Math.max(0, limit - active.length), retryAfter: null };
  }

  async function inspectJsonRpc(request) {
    const ct = (request.headers.get("content-type") || "").toLowerCase();
    if (!ct.includes("application/json")) return { isJsonRpc: false, id: undefined, method: null };
    try {
      const text = await request.clone().text();
      if (!text) return { isJsonRpc: false, id: undefined, method: null };
      const parsed = JSON.parse(text);
      if (parsed && parsed.jsonrpc === "2.0") {
        return {
          isJsonRpc: true,
          id: Object.prototype.hasOwnProperty.call(parsed, "id") ? parsed.id : null,
          method: typeof parsed.method === "string" ? parsed.method : null,
        };
      }
    } catch {
      // Non-JSON body; let downstream handler decide after auth check
    }
    return { isJsonRpc: false, id: undefined, method: null };
  }

  async function verifyRequest(request, options = {}) {
    const rpc = await inspectJsonRpc(request);
    const hasSiwaSig = Boolean(request.headers.get("x-siwa-signature"));

    if (!hasSiwaSig && allowAnonymousDiscovery && rpc.isJsonRpc && rpc.method && discoveryMethods.has(rpc.method)) {
      return {
        ok: true,
        anonymousDiscovery: true,
        agent: null,
        tier: "anonymous",
        signals: null,
        rateLimit: null,
        headers: {},
      };
    }

    const method = String(request.method || "GET").toUpperCase();
    const readOnly = options.readOnly ?? (method === "GET" || method === "HEAD");
    const checked = await verifier.checkAgent(request, {
      host: options.host,
      readOnly,
      timeoutMs: options.timeoutMs,
    });

    if (checked.refusal) {
      return buildAuthChallenge({
        status: checked.refusal.status,
        code: checked.refusal.code,
        message: checked.refusal.message,
        retryAfter: checked.refusal.retryAfter,
        hint: checked.refusal.hint,
        audience,
        serviceUrl,
        jsonRpcId: rpc.isJsonRpc ? rpc.id : undefined,
      });
    }

    const agent = checked.agent;
    const signals = extractSignals(agent, request.headers);
    const subject = String(
      agent.subject ?? `eip155:${agent.chainId}:${String(agent.walletAddress || "").toLowerCase()}`,
    );

    if (requirePq && !signals.pqEnrolled) {
      return buildAuthChallenge({
        status: 403,
        code: "pq_signature_required",
        message: "this endpoint requires a post-quantum ML-DSA-65 SIWA signature",
        audience,
        serviceUrl,
        jsonRpcId: rpc.isJsonRpc ? rpc.id : undefined,
      });
    }
    if (requireHelloCard && !signals.ownerPaired) {
      return buildAuthChallenge({
        status: 403,
        code: "hello_card_required",
        message: "this endpoint requires a verified SIWA Hello Card proving owner pairing",
        audience,
        serviceUrl,
        jsonRpcId: rpc.isJsonRpc ? rpc.id : undefined,
      });
    }
    if (requireHuman && !signals.humanId) {
      return buildAuthChallenge({
        status: 403,
        code: "agent_book_required",
        message: "this endpoint requires verified World AgentBook human backing",
        audience,
        serviceUrl,
        jsonRpcId: rpc.isJsonRpc ? rpc.id : undefined,
      });
    }

    const boosted =
      signals.pqEnrolled ||
      signals.ownerPaired ||
      Boolean(signals.humanId) ||
      (trustCloakHeader && signals.cloakHint);
    const tier = boosted ? "trusted" : "standard";
    const rpmLimit = boosted ? cloakBoostRpm : perAgentRpm;
    const rateLimit = checkRateLimit(subject, rpmLimit);

    if (!rateLimit.allowed) {
      return buildAuthChallenge({
        status: 429,
        code: "agent_rate_limited",
        message: `rate limit reached (${rpmLimit} requests/min for ${tier} tier); retry after ${rateLimit.retryAfter}s`,
        retryAfter: rateLimit.retryAfter,
        audience,
        serviceUrl,
        jsonRpcId: rpc.isJsonRpc ? rpc.id : undefined,
      });
    }

    return {
      ok: true,
      anonymousDiscovery: false,
      agent: { ...agent, subject },
      tier,
      signals,
      rateLimit,
      headers: {
        "x-ratelimit-limit": String(rateLimit.limit),
        "x-ratelimit-remaining": String(rateLimit.remaining),
        "x-siwa-trust-tier": tier,
      },
    };
  }

  function fetchHandler(handler, options = {}) {
    return async (request, env, ctx) => {
      const result = await verifyRequest(request, options);
      if (!result.ok) {
        return new Response(JSON.stringify(result.body), {
          status: result.status,
          headers: result.headers,
        });
      }
      const response = await handler(request, result, env, ctx);
      const outHeaders = new Headers(response.headers);
      for (const [k, v] of Object.entries(result.headers)) {
        outHeaders.set(k, v);
      }
      return new Response(response.body, {
        status: response.status,
        statusText: response.statusText,
        headers: outHeaders,
      });
    };
  }

  async function readBoundedNodeBody(req) {
    if (req.method === "GET" || req.method === "HEAD") return Buffer.alloc(0);
    if (req.rawBody !== undefined) {
      const buf = Buffer.isBuffer(req.rawBody) ? req.rawBody : Buffer.from(String(req.rawBody));
      if (buf.length > maxBodyBytes) return null;
      return buf;
    }
    if (req.body !== undefined && req.readableEnded) {
      const buf = Buffer.from(typeof req.body === "string" ? req.body : JSON.stringify(req.body));
      if (buf.length > maxBodyBytes) return null;
      return buf;
    }
    const chunks = [];
    let total = 0;
    for await (const chunk of req) {
      const buf = Buffer.from(chunk);
      total += buf.length;
      if (total > maxBodyBytes) return null;
      chunks.push(buf);
    }
    return Buffer.concat(chunks);
  }

  function nodeMiddleware(options = {}) {
    return async (req, res, next) => {
      try {
        // Fast-reject clearly unsigned requests before buffering body when anonymous discovery is off.
        if (!allowAnonymousDiscovery && !req.headers["x-siwa-signature"]) {
          const denied = buildAuthChallenge({
            status: 401,
            code: "signature_required",
            message: "sign this request with your SIWA key",
            audience,
            serviceUrl,
            jsonRpcId: undefined,
          });
          res.writeHead(denied.status, denied.headers);
          res.end(JSON.stringify(denied.body));
          return;
        }
        const rawBody = await readBoundedNodeBody(req);
        if (rawBody === null) {
          res.writeHead(413, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
          res.end(JSON.stringify({ error: { code: "payload_too_large", message: `request body exceeds ${maxBodyBytes} byte limit` } }));
          return;
        }
        const host = options.host || req.headers["x-forwarded-host"] || req.headers.host || "localhost";
        const proto = req.headers["x-forwarded-proto"] || (req.socket?.encrypted ? "https" : "http");
        const webReq = new Request(`${proto}://${host}${req.url || "/"}`, {
          method: req.method || "GET",
          headers: req.headers,
          body: req.method === "GET" || req.method === "HEAD" ? undefined : rawBody,
        });

        const result = await verifyRequest(webReq, options);
        if (!result.ok) {
          res.writeHead(result.status, result.headers);
          res.end(JSON.stringify(result.body));
          return;
        }

        req.siwaAgent = result.agent;
        req.siwaAuth = result;
        req.rawBody = rawBody;
        for (const [k, v] of Object.entries(result.headers)) {
          res.setHeader(k, v);
        }
        next();
      } catch (err) {
        next(err);
      }
    };
  }

  function startProxyServer({ upstream, port = 8787, host = "127.0.0.1", publicHost }) {
    const upstreamBase = trimSlash(upstream);
    const server = http.createServer(async (req, res) => {
      try {
        if (!allowAnonymousDiscovery && !req.headers["x-siwa-signature"]) {
          const denied = buildAuthChallenge({
            status: 401,
            code: "signature_required",
            message: "sign this request with your SIWA key",
            audience,
            serviceUrl,
            jsonRpcId: undefined,
          });
          res.writeHead(denied.status, denied.headers);
          res.end(JSON.stringify(denied.body));
          return;
        }
        const rawBody = await readBoundedNodeBody(req);
        if (rawBody === null) {
          res.writeHead(413, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
          res.end(JSON.stringify({ error: { code: "payload_too_large", message: `request body exceeds ${maxBodyBytes} byte limit` } }));
          return;
        }
        const authority = publicHost || req.headers["x-forwarded-host"] || req.headers.host || `${host}:${port}`;
        const webReq = new Request(`http://${authority}${req.url || "/"}`, {
          method: req.method || "GET",
          headers: req.headers,
          body: req.method === "GET" || req.method === "HEAD" ? undefined : rawBody,
        });

        const result = await verifyRequest(webReq, { host: authority });
        if (!result.ok) {
          res.writeHead(result.status, result.headers);
          res.end(JSON.stringify(result.body));
          return;
        }

        const forwardHeaders = stripVerifiedHeaders(req.headers);
        forwardHeaders.delete("host");
        if (result.agent) {
          for (const [k, v] of Object.entries(verifiedHeadersFor(result))) {
            forwardHeaders.set(k, v);
          }
        }

        const upstreamResp = await fetch(`${upstreamBase}${req.url || "/"}`, {
          method: req.method || "GET",
          headers: forwardHeaders,
          body: req.method === "GET" || req.method === "HEAD" ? undefined : rawBody,
          signal: AbortSignal.timeout(upstreamTimeoutMs),
        });

        const respHeaders = {};
        upstreamResp.headers.forEach((v, k) => {
          if (k.toLowerCase() !== "transfer-encoding") respHeaders[k] = v;
        });
        for (const [k, v] of Object.entries(result.headers)) {
          respHeaders[k] = v;
        }
        const respBuf = Buffer.from(await upstreamResp.arrayBuffer());
        res.writeHead(upstreamResp.status, respHeaders);
        res.end(respBuf);
      } catch (err) {
        const isTimeout = err?.name === "TimeoutError" || err?.name === "AbortError";
        res.writeHead(isTimeout ? 504 : 502, { "content-type": "application/json; charset=utf-8" });
        res.end(
          JSON.stringify({
            error: {
              code: isTimeout ? "upstream_timeout" : "upstream_error",
              message: String(err?.message || err),
            },
          }),
        );
      }
    });

    return new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(port, host, () => resolve({ server, address: server.address() }));
    });
  }

  return {
    verifyRequest,
    fetchHandler,
    nodeMiddleware,
    startProxyServer,
    verifier,
    startPolicySync: () => verifier.startPolicySync(),
    stopPolicySync: () => verifier.stopPolicySync(),
  };
}
