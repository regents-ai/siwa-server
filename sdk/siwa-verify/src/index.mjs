// @regents-ai/siwa-verify — Cryptographically verified local read-lease verifier for SIWA.
//
// Security contract:
// 1. Writes (POST/PUT/PATCH/DELETE/etc.) ALWAYS go to `POST /api/shared/siwa/http-verify`.
// 2. Reads (`readOnly: true` on GET/HEAD) may reuse a verifier-signed 60s `siwa-read-lease+jws`
//    cache entry ONLY AFTER performing full local cryptographic verification of:
//      - exact receipt binding, authority binding, wallet/keyId/chainId header binding,
//      - RFC 9421 timestamp/expiry window and covered components,
//      - local single-use replay protection,
//      - secp256k1 EIP-191 signature (`sig1`, for `ecc_only` and `hybrid_both`),
//      - FIPS 204 ML-DSA-65 signature (`sig2`, for `hybrid_both` and `pq_only`) against the
//        verifier-signed `pqPublicKey` bound to `pqKeyId`,
//      - live site policy & denylist snapshot from `GET /api/shared/siwa/lease-state`
//        (invalidating blocked subjects/humans and policyVersion changes immediately).
// 3. Any lease miss, expired lease, smart-wallet signature, unsupported PQ runtime, or
//    policyVersion mismatch fails closed to full remote `http-verify`.

import {
  BODY_COMPONENT,
  DEFAULT_TOLERANCE_SECONDS,
  EMPTY_BODY_DIGEST,
  FORWARDED_HEADERS,
  V2_BASE_COMPONENTS,
  V3_BASE_COMPONENTS,
  arraysEqual,
  buildSigningBase,
  canonicalV2Params,
  checkHeaderSizeBudget,
  hasExactSet,
  lowercaseHeaders,
  normalizeAuthority,
  parsePositiveInt,
  parseSignatureInputs,
  parseSignatures,
  sha256ContentDigest,
} from "./rfc9421.mjs";
import {
  base64UrlToBytes,
  derivePqKeyId,
  isMldsa65Supported,
  verifyEip191Signature,
  verifyJwsWithJwks,
  verifyMldsa65Signature,
} from "./crypto.mjs";

const DEFAULT_SERVICE_URL = "https://siwa.regents.sh";
const DEFAULT_TIMEOUT_MS = 2_000;
const DEFAULT_MAX_LEASE_MS = 60_000;
const DEFAULT_SYNC_POLICY_MS = 30_000;
const DEFAULT_JWKS_TTL_MS = 300_000;
const MAX_CACHE_ENTRIES = 10_000;
const MAX_REPLAY_ENTRIES = 50_000;

function trimSlash(url) {
  return String(url || DEFAULT_SERVICE_URL).replace(/\/+$/, "");
}

function makeRefusal(status, code, message, extra = {}) {
  return {
    refusal: {
      status,
      code,
      message,
      retryAfter: extra.retryAfter ?? null,
      ...(extra.hint ? { hint: extra.hint } : {}),
    },
  };
}

function defaultHostFor(request) {
  const forwarded = request.headers.get("x-forwarded-host");
  if (forwarded) return forwarded.split(",")[0].trim();
  const host = request.headers.get("host");
  if (host) return host.trim();
  try {
    return new URL(request.url).host;
  } catch {
    return "";
  }
}

function readPath(request) {
  const url = new URL(request.url);
  return `${url.pathname}${url.search}`;
}

export function createSiwaVerifier(config = {}) {
  const key = config.key ?? process.env.SIWA_SERVER_KEY ?? "";
  const serviceUrl = trimSlash(config.serviceUrl ?? process.env.SIWA_URL ?? DEFAULT_SERVICE_URL);
  const timeoutMs = config.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const maxLeaseMs = Math.min(config.leaseTtlMs ?? DEFAULT_MAX_LEASE_MS, DEFAULT_MAX_LEASE_MS);
  const syncPolicyMs = config.syncPolicyMs ?? DEFAULT_SYNC_POLICY_MS;
  const toleranceSeconds = config.signatureToleranceSeconds ?? DEFAULT_TOLERANCE_SECONDS;
  const fetchImpl = config.fetch ?? globalThis.fetch;
  const nowFn = config.now ?? (() => Date.now());
  const mldsa65Verifier = config.verifyMldsa65 ?? verifyMldsa65Signature;

  // Map<leaseCacheKey, LeaseEntry>
  const leaseCache = new Map();
  // Map<replayKey, expiresUnixMs>
  const replayCache = new Map();
  // Latest verified JWKS from /.well-known/jwks.json
  let jwksState = { keys: [], fetchedAt: 0 };
  // Latest synced site policy + denylist snapshot from GET /api/shared/siwa/lease-state
  let policySnapshot = null;
  let syncTimer = null;

  function leaseCacheKey(receipt, authority) {
    return `${authority}\0${receipt}`;
  }

  function pruneReplayCache(nowMs) {
    if (replayCache.size < 256) return;
    for (const [k, expMs] of replayCache) {
      if (expMs <= nowMs) replayCache.delete(k);
    }
    while (replayCache.size > MAX_REPLAY_ENTRIES) {
      const oldest = replayCache.keys().next().value;
      if (oldest === undefined) break;
      replayCache.delete(oldest);
    }
  }

  function consumeLocalReplay(replayKey, expiresUnixSeconds, nowMs) {
    pruneReplayCache(nowMs);
    const existing = replayCache.get(replayKey);
    if (existing !== undefined && existing > nowMs) {
      return false;
    }
    replayCache.set(replayKey, expiresUnixSeconds * 1_000);
    return true;
  }

  function pruneLeaseCache(nowMs) {
    if (leaseCache.size > MAX_CACHE_ENTRIES) {
      for (const [k, entry] of leaseCache) {
        if (entry.expiresAtMs <= nowMs) leaseCache.delete(k);
      }
      while (leaseCache.size > MAX_CACHE_ENTRIES) {
        const oldest = leaseCache.keys().next().value;
        if (oldest === undefined) break;
        leaseCache.delete(oldest);
      }
    }
  }

  async function fetchJson(url, init = {}, customTimeoutMs = timeoutMs) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), customTimeoutMs);
    try {
      const res = await fetchImpl(url, { ...init, signal: controller.signal });
      const text = await res.text();
      let body = null;
      try {
        body = text ? JSON.parse(text) : null;
      } catch {
        body = null;
      }
      return { res, body };
    } finally {
      clearTimeout(timer);
    }
  }

  async function loadJwks(force = false) {
    const nowMs = nowFn();
    if (!force && jwksState.keys.length > 0 && nowMs - jwksState.fetchedAt < DEFAULT_JWKS_TTL_MS) {
      return jwksState.keys;
    }
    try {
      const { res, body } = await fetchJson(`${serviceUrl}/.well-known/jwks.json`, {
        method: "GET",
        headers: { accept: "application/json" },
      });
      if (res.ok && body && Array.isArray(body.keys)) {
        jwksState = { keys: body.keys, fetchedAt: nowMs };
        return jwksState.keys;
      }
    } catch {
      // fall through to cached keys if any
    }
    return jwksState.keys;
  }

  async function syncLeaseState() {
    if (!key) return null;
    try {
      const { res, body } = await fetchJson(`${serviceUrl}/api/shared/siwa/lease-state`, {
        method: "GET",
        headers: {
          accept: "application/json",
          authorization: `Bearer ${key}`,
        },
      });
      if (!res.ok || !body?.data) return null;
      const d = body.data;
      const next = {
        siteId: d.siteId,
        audience: d.audience,
        policyVersion: d.policyVersion,
        policies: d.policies ?? {},
        blockedSubjects: new Set((d.blockedSubjects ?? []).map((s) => String(s).toLowerCase())),
        blockedHumans: new Set((d.blockedHumans ?? []).map((h) => String(h))),
        leaseSeconds: d.leaseSeconds ?? 60,
        syncedAtMs: nowFn(),
      };
      const prevVersion = policySnapshot?.policyVersion;
      policySnapshot = next;
      // Immediately evict any lease whose subject/human is now blocked or whose
      // policyVersion drifted (including on the very first policy sync when
      // prevVersion was undefined).
      const versionChanged = prevVersion !== next.policyVersion;
      for (const [k, entry] of leaseCache) {
        const subjectBlocked =
          entry.subject && next.blockedSubjects.has(String(entry.subject).toLowerCase());
        const humanBlocked =
          entry.agentBook?.humanId && next.blockedHumans.has(String(entry.agentBook.humanId));
        if (subjectBlocked || humanBlocked || (versionChanged && entry.policyVersion !== next.policyVersion)) {
          leaseCache.delete(k);
        }
      }
      return next;
    } catch {
      return null;
    }
  }

  function startPolicySync() {
    if (syncTimer) return;
    void syncLeaseState();
    syncTimer = setInterval(() => {
      void syncLeaseState();
    }, syncPolicyMs);
    if (typeof syncTimer.unref === "function") syncTimer.unref();
  }

  function stopPolicySync() {
    if (syncTimer) {
      clearInterval(syncTimer);
      syncTimer = null;
    }
  }

  function clearCache() {
    leaseCache.clear();
    replayCache.clear();
    jwksState = { keys: [], fetchedAt: 0 };
    policySnapshot = null;
  }

  async function verifyHelloCard(cardToken, expectedSubject = null) {
    if (!cardToken || typeof cardToken !== "string") return null;
    let keys = await loadJwks(false);
    let verified = verifyJwsWithJwks(cardToken.trim(), "siwa-hello-card+jws", keys, mldsa65Verifier);
    if (!verified) {
      keys = await loadJwks(true);
      verified = verifyJwsWithJwks(cardToken.trim(), "siwa-hello-card+jws", keys, mldsa65Verifier);
    }
    if (!verified) return null;
    const p = verified.payload;
    if (
      typeof p.cardId !== "string" ||
      typeof p.subject !== "string" ||
      typeof p.name !== "string" ||
      typeof p.person !== "string" ||
      typeof p.pairedOn !== "string" ||
      typeof p.expiresAt !== "string"
    ) {
      return null;
    }
    if (expectedSubject && p.subject.toLowerCase() !== expectedSubject.toLowerCase()) {
      return null;
    }
    const expMs = Date.parse(p.expiresAt);
    if (!Number.isFinite(expMs) || expMs <= nowFn()) return null;
    return {
      cardId: p.cardId,
      subject: p.subject,
      name: p.name,
      person: p.person,
      pairedAt: p.pairedAt,
      pairedOn: p.pairedOn,
      issuedAt: p.issuedAt,
      expiresAt: p.expiresAt,
      alg: verified.alg,
    };
  }

  function checkPolicySnapshotAgainstLease(entry) {
    if (!policySnapshot) return { ok: true };
    const subjLower = entry.agent.subject.toLowerCase();
    if (policySnapshot.blockedSubjects.has(subjLower)) {
      return {
        ok: false,
        refusal: makeRefusal(403, "agent_blocked", "this agent is blocked by this site"),
      };
    }
    const humanId = entry.agent.agentBook?.humanId;
    if (humanId && policySnapshot.blockedHumans.has(String(humanId))) {
      return {
        ok: false,
        refusal: makeRefusal(403, "agent_blocked", "this agent is blocked by this site"),
      };
    }
    if (
      policySnapshot.policyVersion &&
      entry.policyVersion &&
      policySnapshot.policyVersion !== entry.policyVersion
    ) {
      // Site policy or denylist changed since this lease was minted: fall back to remote http-verify.
      return { ok: false, stale: true };
    }
    if (policySnapshot.policies.requirePqHybrid && entry.effectivePolicy === "ecc_only") {
      return {
        ok: false,
        refusal: makeRefusal(
          403,
          "site_policy_pq_required",
          "this site requires a SIWA v3 ML-DSA-65 post-quantum hybrid signature",
        ),
      };
    }
    if (policySnapshot.policies.requireAgentBook && !entry.agent.agentBook) {
      return {
        ok: false,
        refusal: makeRefusal(
          403,
          "site_policy_agent_book_required",
          "this site requires World AgentBook human backing",
        ),
      };
    }
    if (policySnapshot.policies.requireErc8004 && !entry.agent.agentRegistration) {
      return {
        ok: false,
        refusal: makeRefusal(
          403,
          "site_policy_erc8004_required",
          "this site requires an active ERC-8004 agent registration",
        ),
      };
    }
    return { ok: true };
  }

  /**
   * Cryptographically verifies a GET/HEAD request locally against a previously
   * verified 60s lease entry. Returns:
   * - `{ matched: true, agent }` when every cryptographic & policy check passes
   * - `{ matched: true, refusal }` when the request itself is cryptographically invalid,
   *   replayed, downgraded, or blocked by the site's denylist/policy
   * - `{ matched: false }` when no valid lease exists or the lease is stale/unsupported
   *   (caller must fall through to remote `POST /api/shared/siwa/http-verify`).
   */
  async function tryVerifiedLocalLease({ method, path, authority, headers, bodyDigest }) {
    if (method !== "GET" && method !== "HEAD") return { matched: false };
    if (bodyDigest !== null) return { matched: false };
    if (!checkHeaderSizeBudget(headers)) {
      return {
        matched: true,
        ...makeRefusal(401, "http_signature_invalid", "invalid x-siwa-signature header"),
      };
    }

    const receipt = headers["x-siwa-receipt"];
    if (!receipt) return { matched: false };

    const cacheKey = leaseCacheKey(receipt, authority);
    const entry = leaseCache.get(cacheKey);
    const nowMs = nowFn();
    if (!entry) return { matched: false };
    if (entry.expiresAtMs <= nowMs) {
      leaseCache.delete(cacheKey);
      return { matched: false };
    }

    // Live denylist / policy check from /lease-state
    const policyCheck = checkPolicySnapshotAgainstLease(entry);
    if (!policyCheck.ok) {
      leaseCache.delete(cacheKey);
      if (policyCheck.stale) return { matched: false };
      return { matched: true, ...policyCheck.refusal };
    }

    // Verify required base headers and binding to leased identity
    const walletHdr = headers["x-agent-wallet-address"];
    const keyIdHdr = headers["x-key-id"];
    const chainHdr = parsePositiveInt(headers["x-agent-chain-id"]);
    const tsHdr = parsePositiveInt(headers["x-timestamp"]);
    const sigInputHdr = headers["x-siwa-signature-input"];
    const sigHdr = headers["x-siwa-signature"];

    if (!walletHdr || !keyIdHdr || !chainHdr || !tsHdr || !sigInputHdr || !sigHdr) {
      return {
        matched: true,
        ...makeRefusal(401, "http_headers_missing", "missing required signed agent headers"),
      };
    }

    if (
      walletHdr.toLowerCase() !== entry.walletAddress.toLowerCase() ||
      keyIdHdr.toLowerCase() !== entry.keyId.toLowerCase()
    ) {
      return {
        matched: true,
        ...makeRefusal(
          401,
          "receipt_binding_mismatch",
          "receipt audience or claims does not match this request",
        ),
      };
    }
    if (chainHdr !== entry.chainId) {
      return {
        matched: true,
        ...makeRefusal(
          401,
          "receipt_binding_mismatch",
          "x-agent-chain-id does not match SIWA receipt",
        ),
      };
    }

    // Content-digest check for empty read body
    if (headers[BODY_COMPONENT] !== undefined && headers[BODY_COMPONENT] !== EMPTY_BODY_DIGEST) {
      return {
        matched: true,
        ...makeRefusal(
          401,
          "http_body_binding_invalid",
          "content-digest does not match the request body",
        ),
      };
    }

    const inputs = parseSignatureInputs(sigInputHdr);
    if (!inputs) {
      return {
        matched: true,
        ...makeRefusal(401, "http_signature_input_invalid", "invalid x-siwa-signature-input header"),
      };
    }
    const sigs = parseSignatures(sigHdr);
    if (!sigs) {
      return {
        matched: true,
        ...makeRefusal(401, "http_signature_invalid", "invalid x-siwa-signature header"),
      };
    }

    const hasSig1 = Boolean(inputs.sig1 && sigs.sig1);
    const hasSig2 = Boolean(inputs.sig2 && sigs.sig2);
    const presentedPolicy =
      hasSig1 && hasSig2 ? "hybrid_both" : hasSig2 ? "pq_only" : hasSig1 ? "ecc_only" : null;
    if (!presentedPolicy) {
      return {
        matched: true,
        ...makeRefusal(401, "http_signature_invalid", "invalid x-siwa-signature header"),
      };
    }

    // Enforce monotonic policy tier (never allow downgrade below the leased effectivePolicy!)
    if (entry.effectivePolicy === "pq_only" && presentedPolicy !== "pq_only") {
      return {
        matched: true,
        ...makeRefusal(
          401,
          "algorithm_downgrade_refused",
          "request downgraded below agent's enrolled pq_only policy",
        ),
      };
    }
    if (entry.effectivePolicy === "hybrid_both" && presentedPolicy === "ecc_only") {
      return {
        matched: true,
        ...makeRefusal(
          401,
          "pq_signature_required",
          "agent is enrolled in hybrid_both and must present both sig1 and sig2",
        ),
      };
    }
    if (entry.effectivePolicy === "hybrid_both" && presentedPolicy !== "hybrid_both") {
      return {
        matched: true,
        ...makeRefusal(401, "signature_invalid", "hybrid_both policy requires both sig1 and sig2"),
      };
    }
    // If an ecc_only leased agent upgraded to PQ mid-lease, send it to the broker!
    if (entry.effectivePolicy === "ecc_only" && presentedPolicy !== "ecc_only") {
      leaseCache.delete(cacheKey);
      return { matched: false };
    }

    const nowSec = Math.floor(nowMs / 1_000);
    const reqObj = { method, path, authority, headers };

    function validateWindow(parsed) {
      if (parsed.created !== tsHdr) {
        return makeRefusal(401, "http_signature_invalid", "invalid signed request");
      }
      if (parsed.expires - parsed.created > toleranceSeconds) {
        return makeRefusal(
          401,
          "http_signature_invalid",
          "signed request lasts longer than the signature tolerance",
        );
      }
      if (parsed.created > nowSec + toleranceSeconds) {
        return makeRefusal(401, "http_signature_invalid", "signed request is not yet valid");
      }
      if (parsed.created < nowSec - toleranceSeconds) {
        return makeRefusal(401, "http_signature_invalid", "signed request is too old");
      }
      if (parsed.expires <= nowSec) {
        return makeRefusal(401, "http_signature_invalid", "signed request has expired");
      }
      return null;
    }

    const hasContentDigest = headers[BODY_COMPONENT] !== undefined;

    if (entry.effectivePolicy === "ecc_only") {
      const sig1 = inputs.sig1;
      const winErr = validateWindow(sig1);
      if (winErr) return { matched: true, ...winErr };
      if (sig1.keyid !== keyIdHdr) {
        return { matched: true, ...makeRefusal(401, "http_signature_invalid", "invalid signed request") };
      }
      const expectedComps = hasContentDigest
        ? [...V2_BASE_COMPONENTS, BODY_COMPONENT]
        : [...V2_BASE_COMPONENTS];
      if (!hasExactSet(sig1.components, expectedComps)) {
        return {
          matched: true,
          ...makeRefusal(401, "http_required_components_missing", "missing required covered components"),
        };
      }
      const base1 = buildSigningBase(reqObj, sig1.components, canonicalV2Params(sig1));
      if (!base1 || !verifyEip191Signature(entry.walletAddress, base1, sigs.sig1)) {
        return {
          matched: true,
          ...makeRefusal(401, "signature_invalid", "signature does not match wallet"),
        };
      }
      const replayKey = JSON.stringify([
        "wallet",
        entry.walletAddress.toLowerCase(),
        entry.chainId,
        entry.audience,
        sig1.nonce,
        method,
        path,
        "",
      ]);
      if (!consumeLocalReplay(replayKey, sig1.expires, nowMs)) {
        return {
          matched: true,
          ...makeRefusal(409, "request_replayed", "request replay detected"),
        };
      }
    } else {
      // SIWA v3 (`hybrid_both` or `pq_only`)
      const sig2 = inputs.sig2;
      if (!entry.pqPublicKeyBytes || !entry.pqKeyId) {
        leaseCache.delete(cacheKey);
        return { matched: false };
      }

      if (entry.effectivePolicy === "hybrid_both") {
        const sig1 = inputs.sig1;
        if (
          !arraysEqual(sig1.components, sig2.components) ||
          sig1.created !== sig2.created ||
          sig1.expires !== sig2.expires ||
          sig1.nonce !== sig2.nonce
        ) {
          return {
            matched: true,
            ...makeRefusal(
              401,
              "http_signature_input_invalid",
              "invalid x-siwa-signature-input header",
            ),
          };
        }
        const winErr1 = validateWindow(sig1);
        if (winErr1) return { matched: true, ...winErr1 };
        if (sig1.keyid !== keyIdHdr) {
          return { matched: true, ...makeRefusal(401, "http_signature_invalid", "invalid signed request") };
        }
      }

      const winErr2 = validateWindow(sig2);
      if (winErr2) return { matched: true, ...winErr2 };

      const expectedV3 = hasContentDigest
        ? [...V3_BASE_COMPONENTS, BODY_COMPONENT]
        : [...V3_BASE_COMPONENTS];
      if (!arraysEqual(sig2.components, expectedV3)) {
        return {
          matched: true,
          ...makeRefusal(401, "http_required_components_missing", "missing required covered components"),
        };
      }

      const headerPqId = headers["x-siwa-pq-key-id"];
      const derivedPqId = derivePqKeyId(entry.pqPublicKeyBytes);
      if (
        sig2.alg !== "mldsa65" ||
        !derivedPqId ||
        headerPqId !== derivedPqId ||
        sig2.keyid !== derivedPqId ||
        entry.pqKeyId !== derivedPqId
      ) {
        return {
          matched: true,
          ...makeRefusal(401, "pq_signature_invalid", "post-quantum signature key mismatch"),
        };
      }

      // Verify FIPS 204 ML-DSA-65 signature (sig2)
      const base2 = buildSigningBase(reqObj, sig2.components, sig2.rawParams);
      if (!base2 || mldsa65Verifier(base2, sigs.sig2, entry.pqPublicKeyBytes) !== true) {
        return {
          matched: true,
          ...makeRefusal(401, "pq_signature_invalid", "post-quantum signature does not match key"),
        };
      }

      // In hybrid_both, also verify classical secp256k1 EIP-191 signature (sig1)
      if (entry.effectivePolicy === "hybrid_both") {
        const sig1 = inputs.sig1;
        if ((sig1.alg ?? "evm-eip191") !== "evm-eip191") {
          return {
            matched: true,
            ...makeRefusal(401, "pq_algorithm_unsupported", "unsupported classical algorithm"),
          };
        }
        const base1 = buildSigningBase(reqObj, sig1.components, sig1.rawParams);
        if (!base1 || !verifyEip191Signature(entry.walletAddress, base1, sigs.sig1)) {
          return {
            matched: true,
            ...makeRefusal(401, "signature_invalid", "signature does not match wallet"),
          };
        }
      }

      // Local v3 single-use replay check, keyed as `Siwa.HybridRequestAuth` keys it: by the
      // request, never by signature bytes, which differ each time the same request is signed.
      const replayKey = JSON.stringify([
        "siwa_v3",
        entry.walletAddress.toLowerCase(),
        entry.chainId,
        entry.audience,
        sig2.nonce,
        method,
        path,
        "",
      ]);
      if (!consumeLocalReplay(replayKey, sig2.expires, nowMs)) {
        return {
          matched: true,
          ...makeRefusal(409, "request_replayed", "request replay detected"),
        };
      }
    }

    // Optional fresh Hello Card check when request presents one
    let helloCard = entry.agent.helloCard ?? null;
    if (headers["x-siwa-hello-card"]) {
      helloCard = await verifyHelloCard(headers["x-siwa-hello-card"], entry.agent.subject);
    }

    return {
      matched: true,
      agent: {
        ...entry.agent,
        helloCard,
        verifiedLocally: true,
      },
    };
  }

  async function maybeCacheVerifiedLease(agent, receipt, authority) {
    if (!agent?.leaseExpiresAt || !receipt) return;
    // Smart wallets cannot be verified locally without chain RPC; never cache them.
    if (agent.verificationMethod === "erc1271" || agent.verificationMethod === "erc6492") return;

    const nowMs = nowFn();
    const serverExpMs = Date.parse(agent.leaseExpiresAt);
    if (!Number.isFinite(serverExpMs) || serverExpMs <= nowMs) return;

    let effectivePolicy = agent.effectivePolicy ?? "ecc_only";
    let pqKeyId = agent.pqKeyId ?? null;
    let pqPublicKeyB64 = agent.pqPublicKey ?? null;
    let policyVersion = agent.policyVersion ?? null;
    let audience = agent.principal?.audience ?? "";
    let walletAddress = agent.walletAddress;
    let keyId = agent.keyId ?? agent.walletAddress;
    let chainId = agent.chainId;
    let boundedExpMs = Math.min(serverExpMs, nowMs + maxLeaseMs);

    // If the verifier issued a signed `leaseToken` (`siwa-read-lease+jws`), verify it
    // against `/.well-known/jwks.json` and bind all claims from the signed payload.
    if (agent.leaseToken) {
      let keys = await loadJwks(false);
      let verified = verifyJwsWithJwks(agent.leaseToken, "siwa-read-lease+jws", keys, mldsa65Verifier);
      if (!verified) {
        keys = await loadJwks(true);
        verified = verifyJwsWithJwks(agent.leaseToken, "siwa-read-lease+jws", keys, mldsa65Verifier);
      }
      if (!verified) return; // Fail closed: never cache an unverifiable leaseToken!

      const p = verified.payload;
      if (
        typeof p.sub !== "string" ||
        p.sub.toLowerCase() !== agent.subject.toLowerCase() ||
        typeof p.exp !== "number"
      ) {
        return;
      }
      if (p.authority && normalizeAuthority(p.authority) !== authority) return;
      effectivePolicy = p.effectivePolicy ?? effectivePolicy;
      pqKeyId = p.pqKeyId ?? pqKeyId;
      pqPublicKeyB64 = p.pqPublicKey ?? pqPublicKeyB64;
      policyVersion = p.policyVersion ?? policyVersion;
      audience = p.aud ?? audience;
      walletAddress = p.walletAddress ?? walletAddress;
      keyId = p.keyId ?? keyId;
      chainId = p.chainId ?? chainId;
      boundedExpMs = Math.min(boundedExpMs, p.exp * 1_000);
    } else if (effectivePolicy !== "ecc_only") {
      // PQ leases MUST be backed by a verified `leaseToken` JWS.
      return;
    }

    if (boundedExpMs <= nowMs) return;

    let pqPublicKeyBytes = null;
    if (effectivePolicy !== "ecc_only") {
      // A runtime that cannot check ML-DSA-65 never holds a post-quantum lease: those reads stay remote.
      if (!config.verifyMldsa65 && !isMldsa65Supported()) return;
      pqPublicKeyBytes = base64UrlToBytes(pqPublicKeyB64);
      if (!pqPublicKeyBytes || derivePqKeyId(pqPublicKeyBytes) !== pqKeyId) {
        return; // Cannot cryptographically verify PQ requests locally without valid public key
      }
    }

    pruneLeaseCache(nowMs);
    leaseCache.set(leaseCacheKey(receipt, authority), {
      expiresAtMs: boundedExpMs,
      effectivePolicy,
      pqKeyId,
      pqPublicKeyBytes,
      policyVersion,
      audience,
      walletAddress,
      keyId,
      chainId,
      agent: { ...agent },
    });
  }

  async function checkAgent(request, options = {}) {
    if (!key) {
      return makeRefusal(
        503,
        "service_unavailable",
        "this site's SIWA server key is not configured",
      );
    }

    const method = String(request.method || "GET").toUpperCase();
    const authority = normalizeAuthority(options.host ?? defaultHostFor(request));
    if (!authority) {
      return makeRefusal(400, "bad_request", "request has no host");
    }

    const allHeaders = lowercaseHeaders(request.headers);
    if (!allHeaders["x-siwa-signature"]) {
      return makeRefusal(
        401,
        "signature_required",
        "sign this request with your SIWA key",
      );
    }

    const forwarded = {};
    for (const name of FORWARDED_HEADERS) {
      if (allHeaders[name] !== undefined) forwarded[name] = allHeaders[name];
    }

    const path = readPath(request);
    let bodyDigest = null;
    if (method !== "GET" && method !== "HEAD") {
      const bytes = new Uint8Array(await request.clone().arrayBuffer());
      bodyDigest = sha256ContentDigest(bytes);
    }

    const readOnly = Boolean(options.readOnly) && (method === "GET" || method === "HEAD");
    if (readOnly) {
      const localResult = await tryVerifiedLocalLease({
        method,
        path,
        authority,
        headers: forwarded,
        bodyDigest,
      });
      if (localResult.matched) {
        return localResult.agent
          ? { agent: localResult.agent }
          : { refusal: localResult.refusal };
      }
    }

    // Remote verification through SIWA broker
    const envelope = {
      method,
      path,
      authority,
      headers: forwarded,
    };
    if (bodyDigest !== null) envelope.body_digest = bodyDigest;
    if (readOnly) envelope.lease = true;

    try {
      const { res, body } = await fetchJson(
        `${serviceUrl}/api/shared/siwa/http-verify`,
        {
          method: "POST",
          headers: {
            "content-type": "application/json",
            accept: "application/json",
            authorization: `Bearer ${key}`,
          },
          body: JSON.stringify(envelope),
        },
        options.timeoutMs ?? timeoutMs,
      );

      if (res.ok && body?.data?.verified === true) {
        const agent = { ...body.data, verifiedLocally: false };
        if (readOnly && forwarded["x-siwa-receipt"]) {
          await maybeCacheVerifiedLease(agent, forwarded["x-siwa-receipt"], authority);
        }
        return { agent };
      }

      const retryAfter = res.headers.get("retry-after");
      const code = body?.error?.code ?? "verification_failed";
      const message = body?.error?.message ?? "SIWA refused this request";
      const hint = body?.error?.hint;
      const status =
        res.status === 401 || res.status === 403 || res.status === 409 ? res.status : 503;
      return makeRefusal(status, code, message, { retryAfter, hint });
    } catch {
      return makeRefusal(
        503,
        "service_unavailable",
        "could not reach SIWA to verify this request",
      );
    }
  }

  return {
    checkAgent,
    syncLeaseState,
    startPolicySync,
    stopPolicySync,
    verifyHelloCard,
    clearCache,
  };
}
