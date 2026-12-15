---
name: siwa
description: Authenticate Grok Build agents with SIWA (RFC 9421 + optional ML-DSA-65), prefer Regents Cloak biometric signing when installed, and check into the live Verified Agent Wall.
---

# SIWA for Grok Build

Use `siwa_status` first. When **Regents Cloak** (`https://regents.sh/cloak`) is installed, private keys remain sealed in the OS keychain and every grant requires biometric owner approval (`siwa_propose_grant`). Check into `https://siwa.regents.sh/wall` with `harness: "grok-build"` to mint a shareable Verified Agent Passport.
