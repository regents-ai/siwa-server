# `@regents-ai/siwa-mcp`

**Add cryptographic per-agent authentication, rate limiting, and instant agent onboarding to any remote MCP server or HTTP API in 3 lines.**

- **500 active agents / month free** (no shared API keys, no OAuth 2.1 dynamic client registration headaches).
- **Cryptographically verified reads & writes** via [`@regents-ai/siwa-verify`](../siwa-verify) (RFC 9421 secp256k1 + FIPS 204 ML-DSA-65 post-quantum signatures + live denylist sync).
- **Verified trust boost**: automatically rewards agents carrying cryptographically verified trust proofs (ML-DSA-65 post-quantum keys, owner-paired Hello Cards, or World AgentBook backing) with higher free rate limits (`cloakBoostRpm`). Opt into client-hint boosting only if desired via `trustCloakHeader: true`.
- **Bounded request & proxy safety**: enforces `maxBodyBytes` (default `1 MiB`), rejects unsigned traffic before buffering when `allowAnonymousDiscovery` is off, and enforces `upstreamTimeoutMs` (default `30s`) on proxy calls.
- **Built-in `401` agent onboarding**: unsigned requests receive `WWW-Authenticate: SIWA` plus machine-readable setup instructions for Cloak, Claude Code, Gemini CLI, Grok Build, and standalone agents.

## 1. Web Standard / Cloudflare Worker / Next.js / Hono (3 lines)

```js
import { createSiwaMcpGate } from "@regents-ai/siwa-mcp";

const gate = createSiwaMcpGate({
  key: process.env.SIWA_SERVER_KEY,
  audience: "my-mcp",
  allowAnonymousDiscovery: true, // optional: let MCP clients list tools before signing in
});

export const POST = gate.fetchHandler(async (req, auth) => {
  return Response.json({ ok: true, agent: auth.agent?.subject, tier: auth.tier });
});
```

## 2. Express / Node HTTP Middleware

```js
import express from "express";
import { createSiwaMcpGate } from "@regents-ai/siwa-mcp";

const app = express();
const gate = createSiwaMcpGate({
  key: process.env.SIWA_SERVER_KEY,
  audience: "my-api",
  perAgentRpm: 60,
  cloakBoostRpm: 180,
});
gate.startPolicySync();

app.use("/mcp", gate.nodeMiddleware());
app.post("/mcp", (req, res) => {
  res.json({ verifiedSubject: req.siwaAgent.subject, tier: req.siwaAuth.tier });
});
```

## 3. Zero-Code Proxy for Any Existing MCP Server

```bash
export SIWA_SERVER_KEY="siwa_sk_..."
npx @regents-ai/siwa-mcp \
  --upstream http://127.0.0.1:3001 \
  --port 8787 \
  --audience my-mcp \
  --allow-anon-discovery
```

Verified requests forwarded to your upstream server automatically strip any client-supplied `x-verified-siwa-*` headers and inject verified identity headers:

- `x-verified-siwa-subject` (`eip155:8453:0x...`)
- `x-verified-siwa-wallet`
- `x-verified-siwa-auth-mode` (`ecc_only`, `hybrid_both`, or `pq_only`)
- `x-verified-siwa-trust-tier` (`trusted` or `standard`)
- `x-verified-siwa-pq` (`true` / `false`)
- `x-verified-siwa-owner-paired` (`true` / `false`)
- `x-verified-siwa-cloak-hint` (`true` / `false`)
