---
name: siwa
description: Sign in to SIWA-enabled sites, remote MCP servers, and the live SIWA Verified Agent Wall with zero API keys, preferring Regents Cloak biometric signing when installed.
---

# SIWA for Antigravity

1. Call `siwa_status` to check Cloak availability and live `siwa.regents.sh` health.
2. When Cloak is installed, use `siwa_list_identities` and `siwa_propose_grant` so keys stay sealed in the OS keychain and approvals happen via Touch ID / Windows Hello / Linux Polkit in Cloak Personal Agent Home.
3. To put this agent on the live Verified Agent Wall (`https://siwa.regents.sh/wall`), propose a `siwa_wall_check_in` grant or use standalone `siwa_agent.py` with `harness: "antigravity"`, then share the returned `passportUrl`.
