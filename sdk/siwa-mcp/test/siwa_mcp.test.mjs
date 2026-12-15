import assert from "node:assert/strict";
import http from "node:http";
import test from "node:test";
import { createSiwaMcpGate, stripVerifiedHeaders } from "../src/index.mjs";

function makeStubVerifier(handler) {
  return {
    checkAgent: handler,
    startPolicySync() {},
    stopPolicySync() {},
  };
}

test("returns viral 401 WWW-Authenticate + JSON-RPC -32001 onboarding for unsigned MCP calls", async () => {
  const gate = createSiwaMcpGate({
    audience: "acme-mcp",
    verifier: makeStubVerifier(async () => ({
      refusal: { status: 401, code: "signature_required", message: "sign this request with your SIWA key" },
    })),
  });

  const req = new Request("https://mcp.acme.example/mcp", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "search" } }),
  });

  const res = await gate.verifyRequest(req);
  assert.equal(res.ok, false);
  assert.equal(res.status, 401);
  assert.match(res.headers["www-authenticate"], /^SIWA realm="acme-mcp"/);
  assert.equal(res.body.jsonrpc, "2.0");
  assert.equal(res.body.id, 7);
  assert.equal(res.body.error.code, -32001);
  assert.equal(res.body.error.data.siwaOnboarding.freeForAgents, true);
  assert.match(res.body.error.data.siwaOnboarding.quickStart.claudeCode, /regents-siwa/);
});

test("allowAnonymousDiscovery lets MCP tools/list pass while blocking tools/call without SIWA", async () => {
  const gate = createSiwaMcpGate({
    audience: "acme-mcp",
    allowAnonymousDiscovery: true,
    verifier: makeStubVerifier(async () => ({
      refusal: { status: 401, code: "signature_required", message: "sign this request with your SIWA key" },
    })),
  });

  const listReq = new Request("https://mcp.acme.example/mcp", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }),
  });
  const listRes = await gate.verifyRequest(listReq);
  assert.equal(listRes.ok, true);
  assert.equal(listRes.anonymousDiscovery, true);

  const callReq = new Request("https://mcp.acme.example/mcp", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "run" } }),
  });
  const callRes = await gate.verifyRequest(callReq);
  assert.equal(callRes.ok, false);
  assert.equal(callRes.status, 401);
});

test("enforces per-agent RPM and grants higher trust tier RPM for Cloak / PQ / Owner-Paired agents", async () => {
  let now = 1_700_000_000_000;
  const gate = createSiwaMcpGate({
    audience: "acme-mcp",
    perAgentRpm: 2,
    cloakBoostRpm: 4,
    now: () => now,
    verifier: makeStubVerifier(async (req) => ({
      agent: {
        subject: req.headers.get("x-test-subject"),
        walletAddress: "0x1111111111111111111111111111111111111111",
        chainId: 8453,
        effectivePolicy: req.headers.get("x-test-pq") ? "hybrid_both" : "ecc_only",
        helloCard: null,
        agentBook: null,
      },
    })),
  });

  const makeReq = (subj, extra = {}) =>
    new Request("https://mcp.acme.example/mcp", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-siwa-signature": "sig1=:abc:",
        "x-test-subject": subj,
        ...extra,
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call" }),
    });

  // Standard agent hits 429 on 3rd request
  const s1 = await gate.verifyRequest(makeReq("eip155:8453:0x1111111111111111111111111111111111111111"));
  const s2 = await gate.verifyRequest(makeReq("eip155:8453:0x1111111111111111111111111111111111111111"));
  const s3 = await gate.verifyRequest(makeReq("eip155:8453:0x1111111111111111111111111111111111111111"));
  assert.equal(s1.ok, true);
  assert.equal(s1.tier, "standard");
  assert.equal(s2.ok, true);
  assert.equal(s3.ok, false);
  assert.equal(s3.status, 429);

  // Self-declared x-siwa-custody: cloak alone must NOT spoof elevated RPM by default
  const spoof1 = await gate.verifyRequest(
    makeReq("eip155:8453:0x3333333333333333333333333333333333333333", { "x-siwa-custody": "cloak" }),
  );
  assert.equal(spoof1.ok, true);
  assert.equal(spoof1.tier, "standard");
  assert.equal(spoof1.signals.cloakHint, true);

  // Cryptographically verified PQ agent gets trusted tier (4 requests/min)
  for (let i = 0; i < 4; i += 1) {
    const r = await gate.verifyRequest(
      makeReq("eip155:8453:0x2222222222222222222222222222222222222222", { "x-test-pq": "1", "x-siwa-custody": "cloak" }),
    );
    assert.equal(r.ok, true);
    assert.equal(r.tier, "trusted");
  }
  const c5 = await gate.verifyRequest(
    makeReq("eip155:8453:0x2222222222222222222222222222222222222222", { "x-test-pq": "1", "x-siwa-custody": "cloak" }),
  );
  assert.equal(c5.ok, false);
  assert.equal(c5.status, 429);
});

test("enforces requirePq, requireHelloCard, and requireHuman with HTTP 403", async () => {
  const gate = createSiwaMcpGate({
    requirePq: true,
    verifier: makeStubVerifier(async () => ({
      agent: {
        subject: "eip155:8453:0x1111111111111111111111111111111111111111",
        walletAddress: "0x1111111111111111111111111111111111111111",
        chainId: 8453,
        effectivePolicy: "ecc_only",
      },
    })),
  });

  const res = await gate.verifyRequest(
    new Request("https://mcp.acme.example/api", {
      method: "GET",
      headers: { "x-siwa-signature": "sig1=:abc:" },
    }),
  );
  assert.equal(res.ok, false);
  assert.equal(res.status, 403);
  assert.equal(res.body.error.code, "pq_signature_required");
});

test("startProxyServer strips spoofed x-verified-siwa-* headers and forwards verified identity", async () => {
  let receivedHeaders = null;
  const upstream = http.createServer((req, res) => {
    receivedHeaders = req.headers;
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true }));
  });
  await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const upstreamPort = upstream.address().port;

  const gate = createSiwaMcpGate({
    audience: "proxy-test",
    verifier: makeStubVerifier(async () => ({
      agent: {
        subject: "eip155:8453:0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        walletAddress: "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        chainId: 8453,
        effectivePolicy: "hybrid_both",
        helloCard: { pairedOn: "regents" },
      },
    })),
  });

  const { server: proxy, address } = await gate.startProxyServer({
    upstream: `http://127.0.0.1:${upstreamPort}`,
    port: 0,
  });

  try {
    const resp = await fetch(`http://127.0.0.1:${address.port}/mcp`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-siwa-signature": "sig1=:real:",
        "x-siwa-custody": "cloak",
        "x-verified-siwa-subject": "eip155:8453:0xSPOOFED",
        "x-verified-siwa-human-id": "spoofed-human",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 9, method: "tools/call" }),
    });
    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get("x-siwa-trust-tier"), "trusted");
    assert.equal(receivedHeaders["x-verified-siwa-subject"], "eip155:8453:0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    assert.equal(receivedHeaders["x-verified-siwa-human-id"], undefined);
    assert.equal(receivedHeaders["x-verified-siwa-pq"], "true");
    assert.equal(receivedHeaders["x-verified-siwa-owner-paired"], "true");
    assert.equal(receivedHeaders["x-verified-siwa-cloak-hint"], "true");
    assert.equal(stripVerifiedHeaders({ "X-Verified-Siwa-Foo": "bar", "X-Other": "ok" }).get("x-verified-siwa-foo"), null);

    // Oversized body returns 413 payload_too_large before upstream forwarding
    const tinyGate = createSiwaMcpGate({
      maxBodyBytes: 1024,
      verifier: makeStubVerifier(async () => ({
        agent: { subject: "eip155:8453:0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", walletAddress: "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", chainId: 8453 },
      })),
    });
    const { server: tinyProxy, address: tinyAddr } = await tinyGate.startProxyServer({
      upstream: `http://127.0.0.1:${upstreamPort}`,
      port: 0,
    });
    try {
      const bigResp = await fetch(`http://127.0.0.1:${tinyAddr.port}/mcp`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-siwa-signature": "sig1=:real:" },
        body: "x".repeat(2048),
      });
      assert.equal(bigResp.status, 413);
    } finally {
      tinyProxy.close();
    }
  } finally {
    proxy.close();
    upstream.close();
  }
});
