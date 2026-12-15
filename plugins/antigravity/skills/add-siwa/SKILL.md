---
name: add-siwa
description: Wire 1-line SIWA per-agent authentication (@regents-ai/siwa-mcp) into any Express, Next.js, Cloudflare Worker, or remote MCP server (500 active agents/month free).
---

# Add SIWA to Your Server

Call `siwa_add_server_snippet` for the project's framework (`express`, `cloudflare-worker`, `nextjs`, or `proxy`), configure `SIWA_SERVER_KEY` from `https://regents.sh/siwa`, and keep `cloakBoostRpm` higher than `perAgentRpm` to reward Cloak, post-quantum ML-DSA-65, and owner-paired agents.
