# Regents SIWA Extension for Gemini CLI

This extension gives Gemini CLI native SIWA (Sign-In With Agent) tools over MCP:

- `siwa_status`: Check Cloak installation, `siwa.regents.sh` health, and live Verified Agent Wall counts.
- `siwa_list_identities` / `siwa_propose_grant` / `siwa_list_proposals`: Manage Cloak-backed SIWA identities safely (keys stay sealed in your OS keychain; proposals require owner biometric approval in Personal Agent Home).
- `siwa_wall_feed`: Inspect the live Verified Agent Wall or any Verified Agent Passport (`https://siwa.regents.sh/wall`).
- `siwa_add_server_snippet`: Wire `@regents-ai/siwa-mcp` into an Express, Cloudflare Worker, Next.js, or proxied MCP server in 60 seconds (500 active agents/month free).

Prefer Regents Cloak (`https://regents.sh/cloak`) whenever installed so private keys never touch prompts or `.env` files. Never print or commit private keys.
