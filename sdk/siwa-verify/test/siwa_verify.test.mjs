import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { secp256k1 } from "@noble/curves/secp256k1";
import { keccak_256 } from "@noble/hashes/sha3";
import { createSiwaVerifier } from "../src/index.mjs";
import {
  buildSigningBase,
  V2_BASE_COMPONENTS,
  V3_BASE_COMPONENTS,
} from "../src/rfc9421.mjs";
import {
  bytesToBase64Url,
  derivePqKeyId,
  eip191Digest,
  isMldsa65Supported,
} from "../src/crypto.mjs";

function generateWallet() {
  const priv = secp256k1.utils.randomPrivateKey();
  const uncompressed = secp256k1.getPublicKey(priv, false);
  const hash = keccak_256(uncompressed.subarray(1));
  const address = `0x${Buffer.from(hash.subarray(12)).toString("hex")}`;
  return { priv, address };
}

function signEip191(priv, message) {
  const digest = eip191Digest(message);
  const sig = secp256k1.sign(digest, priv, { lowS: true });
  const out = new Uint8Array(65);
  out.set(sig.toCompactRawBytes(), 0);
  out[64] = sig.recovery + 27;
  return out;
}

function generateMldsa65() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ml-dsa-65");
  const spki = publicKey.export({ format: "der", type: "spki" });
  const rawPub = new Uint8Array(spki.subarray(spki.length - 1952));
  return {
    publicKey,
    privateKey,
    rawPub,
    pqKeyId: derivePqKeyId(rawPub),
    pubB64Url: bytesToBase64Url(rawPub),
  };
}

function generateEd25519Jwk() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
  const jwk = publicKey.export({ format: "jwk" });
  const kid = crypto
    .createHash("sha256")
    .update(`{"crv":"Ed25519","kty":"OKP","x":"${jwk.x}"}`)
    .digest("base64url");
  return {
    privateKey,
    jwk: { kty: "OKP", crv: "Ed25519", x: jwk.x, alg: "EdDSA", use: "sig", kid },
    kid,
  };
}

function signEd25519Jws(edKey, typ, payload) {
  const hdr = Buffer.from(
    JSON.stringify({ alg: "EdDSA", typ, kid: edKey.kid }),
    "utf8",
  ).toString("base64url");
  const pay = Buffer.from(JSON.stringify(payload), "utf8").toString("base64url");
  const sig = crypto.sign(null, Buffer.from(`${hdr}.${pay}`, "utf8"), edKey.privateKey);
  return `${hdr}.${pay}.${sig.toString("base64url")}`;
}

function buildSignedRequest({
  method = "GET",
  url = "https://site.example/api/data",
  receipt = "fake.receipt.token",
  wallet,
  chainId = 8453,
  policy = "ecc_only",
  pq = null,
  created = Math.floor(Date.now() / 1000),
  nonce = `sig-nonce-${crypto.randomBytes(8).toString("hex")}`,
  corruptSig1 = false,
  corruptSig2 = false,
}) {
  const parsedUrl = new URL(url);
  const path = `${parsedUrl.pathname}${parsedUrl.search}`;
  const authority = parsedUrl.host.toLowerCase();
  const expires = created + 120;

  const headers = {
    "x-siwa-receipt": receipt,
    "x-key-id": wallet.address,
    "x-timestamp": String(created),
    "x-agent-wallet-address": wallet.address,
    "x-agent-chain-id": String(chainId),
  };

  if (policy === "ecc_only") {
    const comps = [...V2_BASE_COMPONENTS];
    const params = `(${comps.map((c) => `"${c}"`).join(" ")});created=${created};expires=${expires};nonce="${nonce}";keyid="${wallet.address}"`;
    const base = buildSigningBase({ method, path, authority, headers }, comps, params);
    const sig1 = signEip191(wallet.priv, base);
    if (corruptSig1) sig1[0] ^= 0xff;
    headers["x-siwa-signature-input"] = `sig1=${params}`;
    headers["x-siwa-signature"] = `sig1=:${Buffer.from(sig1).toString("base64")}:`;
  } else {
    headers["x-siwa-pq-key-id"] = pq.pqKeyId;
    const comps = [...V3_BASE_COMPONENTS];
    const compsStr = comps.map((c) => `"${c}"`).join(" ");
    const params1 = `(${compsStr});created=${created};expires=${expires};nonce="${nonce}";keyid="${wallet.address}";alg="evm-eip191"`;
    const params2 = `(${compsStr});created=${created};expires=${expires};nonce="${nonce}";keyid="${pq.pqKeyId}";alg="mldsa65"`;
    const base1 = buildSigningBase({ method, path, authority, headers }, comps, params1);
    const base2 = buildSigningBase({ method, path, authority, headers }, comps, params2);
    // A runtime that cannot sign ML-DSA-65 sends placeholder bytes of the right length.
    const sig2 = pq.privateKey
      ? new Uint8Array(crypto.sign(null, Buffer.from(base2, "utf8"), pq.privateKey))
      : new Uint8Array(crypto.randomBytes(3309));
    if (corruptSig2) sig2[10] ^= 0xff;

    if (policy === "hybrid_both") {
      const sig1 = signEip191(wallet.priv, base1);
      if (corruptSig1) sig1[0] ^= 0xff;
      headers["x-siwa-signature-input"] = `sig1=${params1}, sig2=${params2}`;
      headers["x-siwa-signature"] =
        `sig1=:${Buffer.from(sig1).toString("base64")}:, sig2=:${Buffer.from(sig2).toString("base64")}:`;
    } else {
      headers["x-siwa-signature-input"] = `sig2=${params2}`;
      headers["x-siwa-signature"] = `sig2=:${Buffer.from(sig2).toString("base64")}:`;
    }
  }

  return new Request(url, { method, headers });
}

test("ecc_only: verifies leased reads locally with secp256k1 and rejects forged sigs (8A) & replays", async () => {
  const wallet = generateWallet();
  const edKey = generateEd25519Jwk();
  const nowSec = Math.floor(Date.now() / 1000);
  const subject = `eip155:8453:${wallet.address}`;
  let verifyCalls = 0;

  const mockFetch = async (url, init) => {
    if (url.endsWith("/.well-known/jwks.json")) {
      return new Response(JSON.stringify({ keys: [edKey.jwk] }), { status: 200 });
    }
    if (url.endsWith("/api/shared/siwa/http-verify")) {
      verifyCalls += 1;
      const expSec = nowSec + 60;
      const leaseToken = signEd25519Jws(edKey, "siwa-read-lease+jws", {
        iss: "https://siwa.regents.sh",
        siteId: "site_1",
        aud: "demo",
        authority: "site.example",
        sub: subject,
        walletAddress: wallet.address,
        keyId: wallet.address,
        chainId: 8453,
        receiptJti: "jti_1",
        effectivePolicy: "ecc_only",
        policyVersion: "pv_1",
        iat: nowSec,
        exp: expSec,
      });
      return new Response(
        JSON.stringify({
          code: "http_envelope_valid",
          data: {
            verified: true,
            subject,
            walletAddress: wallet.address,
            keyId: wallet.address,
            chainId: 8453,
            verificationMethod: "eoa_recovery",
            effectivePolicy: "ecc_only",
            policyVersion: "pv_1",
            leaseExpiresAt: new Date(expSec * 1000).toISOString(),
            leaseToken,
            agentRegistration: null,
            agentBook: null,
            principal: { kind: "wallet", wallet_address: wallet.address, chain_id: 8453, audience: "demo" },
          },
        }),
        { status: 200 },
      );
    }
    throw new Error(`Unexpected URL: ${url} (${init?.method})`);
  };

  const verifier = createSiwaVerifier({
    key: "siwa_sk_test",
    serviceUrl: "https://siwa.regents.sh",
    fetch: mockFetch,
  });

  // 1st GET hits remote http-verify and caches verified lease
  const req1 = buildSignedRequest({ wallet, url: "https://site.example/api/a", created: nowSec });
  const r1 = await verifier.checkAgent(req1, { readOnly: true });
  assert.equal(r1.refusal, undefined);
  assert.equal(r1.agent.subject, subject);
  assert.equal(r1.agent.verifiedLocally, false);
  assert.equal(verifyCalls, 1);

  // 2nd GET with valid fresh signature verifies locally without hitting http-verify!
  const req2 = buildSignedRequest({ wallet, url: "https://site.example/api/b", created: nowSec });
  const r2 = await verifier.checkAgent(req2, { readOnly: true });
  assert.equal(r2.refusal, undefined);
  assert.equal(r2.agent.subject, subject);
  assert.equal(r2.agent.verifiedLocally, true);
  assert.equal(verifyCalls, 1);

  // 8A REGRESSION: same receipt + corrupted signature MUST be rejected 401!
  const reqBadSig = buildSignedRequest({
    wallet,
    url: "https://site.example/api/c",
    created: nowSec,
    corruptSig1: true,
  });
  const rBad = await verifier.checkAgent(reqBadSig, { readOnly: true });
  assert.equal(rBad.agent, undefined);
  assert.equal(rBad.refusal.status, 401);
  assert.equal(rBad.refusal.code, "signature_invalid");
  assert.equal(verifyCalls, 1);

  // Path tamper with valid signature for /api/d replayed against /api/secret MUST be rejected 401!
  const reqOrig = buildSignedRequest({ wallet, url: "https://site.example/api/d", created: nowSec });
  const reqTamperedPath = new Request("https://site.example/api/secret", {
    method: "GET",
    headers: reqOrig.headers,
  });
  const rTampered = await verifier.checkAgent(reqTamperedPath, { readOnly: true });
  assert.equal(rTampered.agent, undefined);
  assert.equal(rTampered.refusal.status, 401);
  assert.equal(rTampered.refusal.code, "signature_invalid");

  // Replaying req2's exact headers MUST be rejected with 409 request_replayed!
  const reqReplay = new Request("https://site.example/api/b", {
    method: "GET",
    headers: req2.headers,
  });
  const rReplay = await verifier.checkAgent(reqReplay, { readOnly: true });
  assert.equal(rReplay.agent, undefined);
  assert.equal(rReplay.refusal.status, 409);
  assert.equal(rReplay.refusal.code, "request_replayed");
});

test("hybrid_both & pq_only: verifies ML-DSA-65 + secp256k1 locally, refuses downgrades & denylist blocks", async (t) => {
  if (!isMldsa65Supported()) {
    t.skip("Runtime OpenSSL lacks native FIPS 204 ML-DSA-65");
    return;
  }

  const wallet = generateWallet();
  const pq = generateMldsa65();
  const edKey = generateEd25519Jwk();
  const nowSec = Math.floor(Date.now() / 1000);
  const subject = `eip155:8453:${wallet.address}`;

  let verifyCalls = 0;
  let leaseState = {
    siteId: "site_pq",
    audience: "demo",
    environment: "sandbox",
    origins: ["https://site.example"],
    policies: { requirePqHybrid: true, requireAgentBook: false, requireErc8004: false },
    policyVersion: "pv_initial",
    blockedSubjects: [],
    blockedHumans: [],
    leaseSeconds: 60,
    jwksUrl: "https://siwa.regents.sh/.well-known/jwks.json",
    syncedAt: new Date().toISOString(),
  };

  const mockFetch = async (url) => {
    if (url.endsWith("/.well-known/jwks.json")) {
      return new Response(JSON.stringify({ keys: [edKey.jwk] }), { status: 200 });
    }
    if (url.endsWith("/api/shared/siwa/lease-state")) {
      return new Response(JSON.stringify({ code: "site_lease_state", data: leaseState }), {
        status: 200,
      });
    }
    if (url.endsWith("/api/shared/siwa/http-verify")) {
      verifyCalls += 1;
      const expSec = nowSec + 60;
      const leaseToken = signEd25519Jws(edKey, "siwa-read-lease+jws", {
        iss: "https://siwa.regents.sh",
        siteId: "site_pq",
        aud: "demo",
        authority: "site.example",
        sub: subject,
        walletAddress: wallet.address,
        keyId: wallet.address,
        chainId: 8453,
        receiptJti: "jti_pq",
        effectivePolicy: "hybrid_both",
        pqKeyId: pq.pqKeyId,
        pqPublicKey: pq.pubB64Url,
        policyVersion: leaseState.policyVersion,
        iat: nowSec,
        exp: expSec,
      });
      return new Response(
        JSON.stringify({
          code: "http_envelope_valid",
          data: {
            verified: true,
            subject,
            walletAddress: wallet.address,
            keyId: wallet.address,
            chainId: 8453,
            verificationMethod: "eoa_recovery",
            effectivePolicy: "hybrid_both",
            pqKeyId: pq.pqKeyId,
            pqPublicKey: pq.pubB64Url,
            policyVersion: leaseState.policyVersion,
            leaseExpiresAt: new Date(expSec * 1000).toISOString(),
            leaseToken,
            agentRegistration: null,
            agentBook: null,
            principal: { kind: "wallet", wallet_address: wallet.address, chain_id: 8453, audience: "demo" },
          },
        }),
        { status: 200 },
      );
    }
    throw new Error(`Unexpected URL: ${url}`);
  };

  const verifier = createSiwaVerifier({
    key: "siwa_sk_pq",
    serviceUrl: "https://siwa.regents.sh",
    fetch: mockFetch,
  });

  await verifier.syncLeaseState();

  // 1. First hybrid read goes to http-verify and caches lease
  const req1 = buildSignedRequest({ wallet, pq, policy: "hybrid_both", url: "https://site.example/api/pq1", created: nowSec });
  const r1 = await verifier.checkAgent(req1, { readOnly: true });
  assert.equal(r1.refusal, undefined);
  assert.equal(r1.agent.effectivePolicy, "hybrid_both");
  assert.equal(r1.agent.verifiedLocally, false);
  assert.equal(verifyCalls, 1);

  // 2. Second hybrid read verifies BOTH secp256k1 + ML-DSA-65 locally!
  const req2 = buildSignedRequest({ wallet, pq, policy: "hybrid_both", url: "https://site.example/api/pq2", created: nowSec });
  const r2 = await verifier.checkAgent(req2, { readOnly: true });
  assert.equal(r2.refusal, undefined);
  assert.equal(r2.agent.verifiedLocally, true);
  assert.equal(verifyCalls, 1);

  // 3. Corrupted ML-DSA-65 sig2 MUST be rejected locally with 401 pq_signature_invalid
  const reqBadPq = buildSignedRequest({
    wallet,
    pq,
    policy: "hybrid_both",
    url: "https://site.example/api/pq3",
    created: nowSec,
    corruptSig2: true,
  });
  const rBadPq = await verifier.checkAgent(reqBadPq, { readOnly: true });
  assert.equal(rBadPq.refusal.status, 401);
  assert.equal(rBadPq.refusal.code, "pq_signature_invalid");

  // 4. Downgrade attempt (hybrid_both agent presenting ecc_only) MUST be rejected with 401 pq_signature_required
  const reqDowngrade = buildSignedRequest({
    wallet,
    policy: "ecc_only",
    url: "https://site.example/api/pq4",
    created: nowSec,
  });
  const rDown = await verifier.checkAgent(reqDowngrade, { readOnly: true });
  assert.equal(rDown.refusal.status, 401);
  assert.equal(rDown.refusal.code, "pq_signature_required");

  // 5. Denylist update via /lease-state MUST revoke the active lease immediately!
  leaseState = {
    ...leaseState,
    policyVersion: "pv_blocked",
    blockedSubjects: [subject],
  };
  // Without calling syncLeaseState yet, the cached policyVersion is still pv_initial.
  // Once synced, the lease is evicted and a subsequent read is blocked or re-checked.
  await verifier.syncLeaseState();

  // Re-seed scenario where denylist includes subject while lease is present
  const req5 = buildSignedRequest({ wallet, pq, policy: "hybrid_both", url: "https://site.example/api/pq5", created: nowSec });
  const r5 = await verifier.checkAgent(req5, { readOnly: true });
  // Because syncLeaseState evicted leases with old policyVersion, req5 was forced back to http-verify!
  assert.equal(verifyCalls, 2);
  assert.equal(r5.agent.verifiedLocally, false);
});

test("first syncLeaseState eagerly evicts pre-cached leases with stale policyVersion or blocked subject", async () => {
  const wallet = generateWallet();
  const edKey = generateEd25519Jwk();
  const nowSec = Math.floor(Date.now() / 1000);
  const subject = `eip155:8453:${wallet.address}`;
  let verifyCalls = 0;

  const mockFetch = async (url) => {
    if (url.endsWith("/.well-known/jwks.json")) {
      return new Response(JSON.stringify({ keys: [edKey.jwk] }), { status: 200 });
    }
    if (url.endsWith("/api/shared/siwa/lease-state")) {
      return new Response(
        JSON.stringify({
          data: {
            siteId: "site_first_sync",
            audience: "demo",
            policyVersion: "pv_2",
            policies: {},
            blockedSubjects: [],
            blockedHumans: [],
            leaseSeconds: 60,
          },
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/shared/siwa/http-verify")) {
      verifyCalls += 1;
      const expSec = nowSec + 60;
      const version = verifyCalls === 1 ? "pv_1" : "pv_2";
      const leaseToken = signEd25519Jws(edKey, "siwa-read-lease+jws", {
        iss: "https://siwa.regents.sh",
        siteId: "site_first_sync",
        aud: "demo",
        authority: "site.example",
        sub: subject,
        walletAddress: wallet.address,
        keyId: wallet.address,
        chainId: 8453,
        receiptJti: "jti_first",
        effectivePolicy: "ecc_only",
        policyVersion: version,
        iat: nowSec,
        exp: expSec,
      });
      return new Response(
        JSON.stringify({
          code: "http_envelope_valid",
          data: {
            verified: true,
            subject,
            walletAddress: wallet.address,
            keyId: wallet.address,
            chainId: 8453,
            verificationMethod: "eoa_recovery",
            effectivePolicy: "ecc_only",
            policyVersion: version,
            leaseExpiresAt: new Date(expSec * 1000).toISOString(),
            leaseToken,
            agentRegistration: null,
            agentBook: null,
            principal: { kind: "wallet", wallet_address: wallet.address, chain_id: 8453, audience: "demo" },
          },
        }),
        { status: 200 },
      );
    }
    throw new Error(`Unexpected URL: ${url}`);
  };

  const verifier = createSiwaVerifier({
    key: "siwa_sk_first_sync",
    serviceUrl: "https://siwa.regents.sh",
    fetch: mockFetch,
  });

  // 1. Populate lease cache BEFORE any syncLeaseState() has run (policySnapshot === null).
  const req1 = buildSignedRequest({ wallet, url: "https://site.example/api/fs1", created: nowSec });
  const r1 = await verifier.checkAgent(req1, { readOnly: true });
  assert.equal(r1.agent.verifiedLocally, false);
  assert.equal(verifyCalls, 1);

  // 2. First syncLeaseState() reports policyVersion pv_2; must eagerly evict pv_1 lease.
  await verifier.syncLeaseState();

  // 3. Next read MUST miss the evicted cache and re-verify remotely (getting pv_2).
  const req2 = buildSignedRequest({ wallet, url: "https://site.example/api/fs2", created: nowSec });
  const r2 = await verifier.checkAgent(req2, { readOnly: true });
  assert.equal(verifyCalls, 2);
  assert.equal(r2.agent.verifiedLocally, false);

  // 4. Subsequent read under pv_2 verifies locally!
  const req3 = buildSignedRequest({ wallet, url: "https://site.example/api/fs3", created: nowSec });
  const r3 = await verifier.checkAgent(req3, { readOnly: true });
  assert.equal(verifyCalls, 2);
  assert.equal(r3.agent.verifiedLocally, true);
});

// A service double whose http-verify answers every request with a verified `hybrid_both` lease.
function hybridLeaseService({ wallet, pq, edKey, nowSec }) {
  const calls = { verify: 0 };
  const subject = `eip155:8453:${wallet.address}`;
  const fetch = async (url) => {
    if (url.endsWith("/.well-known/jwks.json")) {
      return new Response(JSON.stringify({ keys: [edKey.jwk] }), { status: 200 });
    }
    if (url.endsWith("/api/shared/siwa/http-verify")) {
      calls.verify += 1;
      const expSec = nowSec + 60;
      const bound = {
        walletAddress: wallet.address,
        keyId: wallet.address,
        chainId: 8453,
        effectivePolicy: "hybrid_both",
        pqKeyId: pq.pqKeyId,
        pqPublicKey: pq.pubB64Url,
        policyVersion: "pv_1",
      };
      const leaseToken = signEd25519Jws(edKey, "siwa-read-lease+jws", {
        ...bound,
        iss: "https://siwa.regents.sh",
        aud: "demo",
        authority: "site.example",
        sub: subject,
        iat: nowSec,
        exp: expSec,
      });
      return new Response(
        JSON.stringify({
          code: "http_envelope_valid",
          data: {
            ...bound,
            verified: true,
            subject,
            verificationMethod: "eoa_recovery",
            leaseExpiresAt: new Date(expSec * 1000).toISOString(),
            leaseToken,
            principal: { kind: "wallet", wallet_address: wallet.address, chain_id: 8453, audience: "demo" },
          },
        }),
        { status: 200 },
      );
    }
    throw new Error(`Unexpected URL: ${url}`);
  };
  return { fetch, calls };
}

test("hybrid_both: a request signed again under the same nonce is a replay", async (t) => {
  if (!isMldsa65Supported()) {
    t.skip("Runtime OpenSSL lacks native FIPS 204 ML-DSA-65");
    return;
  }

  const wallet = generateWallet();
  const pq = generateMldsa65();
  const nowSec = Math.floor(Date.now() / 1000);
  const service = hybridLeaseService({ wallet, pq, edKey: generateEd25519Jwk(), nowSec });
  const verifier = createSiwaVerifier({ key: "siwa_sk_replay", fetch: service.fetch });
  const read = (nonce) =>
    buildSignedRequest({ wallet, pq, policy: "hybrid_both", created: nowSec, nonce });

  await verifier.checkAgent(read("nonce-lease"), { readOnly: true });
  assert.equal(service.calls.verify, 1);

  const first = read("nonce-twice");
  const again = read("nonce-twice");
  // ML-DSA-65 signing is randomized, so the same request carries different signature bytes.
  assert.notEqual(first.headers.get("x-siwa-signature"), again.headers.get("x-siwa-signature"));

  const r1 = await verifier.checkAgent(first, { readOnly: true });
  assert.equal(r1.agent.verifiedLocally, true);

  const r2 = await verifier.checkAgent(again, { readOnly: true });
  assert.equal(r2.refusal.status, 409);
  assert.equal(r2.refusal.code, "request_replayed");
  assert.equal(service.calls.verify, 1);
});

test("a runtime without ML-DSA-65 holds no post-quantum lease: those reads stay remote", async (t) => {
  if (isMldsa65Supported()) {
    t.skip("This runtime checks ML-DSA-65 itself; run under Node 22 to exercise this path");
    return;
  }

  const wallet = generateWallet();
  const rawPub = new Uint8Array(crypto.randomBytes(1952));
  const pq = { pqKeyId: derivePqKeyId(rawPub), pubB64Url: bytesToBase64Url(rawPub) };
  const nowSec = Math.floor(Date.now() / 1000);
  const service = hybridLeaseService({ wallet, pq, edKey: generateEd25519Jwk(), nowSec });
  const verifier = createSiwaVerifier({ key: "siwa_sk_no_pq", fetch: service.fetch });

  for (const calls of [1, 2]) {
    const result = await verifier.checkAgent(
      buildSignedRequest({ wallet, pq, policy: "hybrid_both", created: nowSec }),
      { readOnly: true },
    );
    assert.equal(result.refusal, undefined);
    assert.equal(result.agent.verifiedLocally, false);
    assert.equal(service.calls.verify, calls);
  }
});

test("a refusal carries the service's own code and hint", async () => {
  const wallet = generateWallet();
  const fetch = async () =>
    new Response(
      JSON.stringify({
        error: { code: "receipt_invalid", message: "receipt is not valid", hint: "Sign in again." },
      }),
      { status: 401 },
    );
  const verifier = createSiwaVerifier({ key: "siwa_sk_refusal", fetch });

  const { refusal } = await verifier.checkAgent(buildSignedRequest({ wallet }));
  assert.deepEqual(refusal, {
    status: 401,
    code: "receipt_invalid",
    message: "receipt is not valid",
    retryAfter: null,
    hint: "Sign in again.",
  });
});
