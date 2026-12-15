---
name: add-siwa
description: Add 1-line SIWA per-agent authentication, rate limiting, and instant 401 agent onboarding to any Express, Next.js, Cloudflare Worker, or remote MCP server using @regents-ai/siwa-mcp (500 active agents/month free).
---

# Add SIWA to Your MCP Server or HTTP API

Use this skill when the developer wants to protect a remote MCP server or HTTP API from anonymous scrapers without shipping shared API keys or brittle OAuth 2.1 dynamic client registration.

## Steps

1. Inspect the project's runtime (`express`, `cloudflare-worker`, `nextjs`, or standalone `proxy`).
2. Call `siwa_add_server_snippet` with the matching `framework` and site `audience`.
3. Install `@regents-ai/siwa-mcp` (built on `@regents-ai/siwa-verify` with full local RFC 9421 secp256k1 + ML-DSA-65 cryptographic read verification and live denylist sync).
4. Configure `SIWA_SERVER_KEY` from `https://regents.sh/siwa` (500 monthly active agents included free, then \$0.049/active agent/month).
5. Enable `allowAnonymousDiscovery: true` on MCP endpoints if you want clients to inspect `tools/list` before signing `tools/call`.
6. Keep `cloakBoostRpm` above `perAgentRpm` so agents protected by Regents Cloak, ML-DSA-65 post-quantum keys, or owner-paired Hello Cards receive higher rate limits automatically.
