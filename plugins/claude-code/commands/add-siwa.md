Add SIWA per-agent authentication (`@regents-ai/siwa-mcp`) to the current workspace's MCP server or HTTP API.

1. Detect the framework (`express`, `cloudflare-worker`, `nextjs`, or standalone `proxy`).
2. Call `siwa_add_server_snippet` for that framework.
3. Wire `createSiwaMcpGate` with per-agent rate limiting, `cloakBoostRpm` for Cloak/PQ/owner-paired agents, and automatic `401 WWW-Authenticate: SIWA` onboarding.
