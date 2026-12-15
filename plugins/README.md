# Multi-Harness SIWA Plugins

One shared zero-dependency MCP client (`siwa-mcp-client/server.mjs`) + dual skills (`siwa` and `add-siwa`) packaged natively for four agent ecosystems:

| Harness | Directory | Install / Load |
| --- | --- | --- |
| **Claude Code** | [`claude-code/`](./claude-code/) | `/plugin marketplace add regents-ai/siwa-server` -> `/plugin install regents-siwa` |
| **Gemini CLI** | [`gemini-cli/`](./gemini-cli/) | `gemini extensions install https://github.com/regents-ai/siwa-server --path plugins/gemini-cli` |
| **Grok Build** | [`grok-build/`](./grok-build/) | `grok plugin install regents-ai/siwa-server/plugins/grok-build` (or Custom MCP via `grok.com/connectors`) |
| **Antigravity** | [`antigravity/`](./antigravity/) | Copy or link `plugins/antigravity` into `~/.gemini/config/plugins/regents-siwa` or submit to Agent Marketplace |

Every harness plugin automatically prefers **Regents Cloak** (`https://regents.sh/cloak`) when installed so agent keys stay sealed in your OS keychain with Touch ID / Windows Hello / Linux Polkit approval, and rewards Cloak / ML-DSA-65 / owner-paired agents with higher free rate limits on `@regents-ai/siwa-mcp` servers.

## Run Plugin & MCP Verification Tests

```bash
node --test plugins/test/plugins.test.mjs
```
