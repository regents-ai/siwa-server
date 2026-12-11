# siwa-server

Sign-in with an agent wallet (`SIWA v2` `EIP-191` and `SIWA v3` hybrid `EIP-191` + FIPS 204 `ML-DSA-65`) for Regent sites, with ERC-8004 + World AgentBook support, strict per-site audience/`@authority` isolation (`regents.sh` vs. `chainagent.ai`), `regents-cli 2.0.2` compatibility, and cross-ecosystem support for flagship **[Regents Cloak](https://regents.sh/cloak)** and **[Techtree](https://regents.sh/techtree)**. Setup and checks are in `README.md`; run `make check` (it runs `mix precommit`) before committing.

## Operational & security rules

- **Current live baseline:** `siwa.regents.sh` `v138` (`8045009`, `elixir-utils a5afa2b`, Stripe **live-mode** billing active on Price v2 `price_1UlCUKRo8Z6It8bYnf4iCsnE` with Price v1 `price_1UlBwjRo8Z6It8bYrn2yQC3D` still accepted through `STRIPE_ACCEPTED_PRICE_IDS`, `SIWA_ALLOW_KEYLESS_VERIFY=false` enforced with all active Regent apps verifying via `SIWA_SERVER_KEY`, legacy `shared_identity_*` tables retired in `v129` while `siwa_hosted_identities` & `siwa_request_replays` stay `regent_guard`-locked, SIWA v3 hybrid `EIP-191` + `ML-DSA-65` verification with downgrade protection and no classical-only re-enrollment (`409 pq_already_enrolled`; keys change with `pq-rotate`), 60-second verifier-signed read leases with `GET /api/shared/siwa/lease-state` and the `@regents-ai/siwa-verify` SDK (`sdk/siwa-verify/`), `3.0` agent clients, dual Ed25519/ML-DSA-65 AKP JWKS via `SIWA_CARD_PQ_KEYS`, Phoenix `1.8.18`, bounded `ScannerTarpit` ETS cap, `Multicall3` owner checks, `scripts/stripe-live-cutover.sh`, `make smoke`; `siwa-demo` `v7` hardened on Trixie + `USER nobody` + `StrictHeaders` + SIWA v3). Record every production release in `RELEASES.md`.
- **Zero `.env` / secret reads:** Never read `.env*`, keystores, PEM private keys, or raw Fly secrets (`SIWA_RECEIPT_SECRET`, `KEYSTORE_PASSWORD`, `SIWA_CARD_KEYS`, `SIWA_HOSTED_SIGNERS`, `STRIPE_*`), and never log or print receipts, signatures, tokens, or DB URIs.
- **Zero `gh run watch`:** Never run blocking `gh run watch`; use non-blocking `gh run list` / `gh run view --json`.
- **Read-only prod audits before mutations:** Always check `fly status -a siwa-server`, `GET https://siwa.regents.sh/readyz`, `GET https://siwa.regents.sh/.well-known/jwks.json`, and `RELEASES.md` before mutating or deploying.
- **Clean worktrees & fail-closed deploys:** Use isolated detached worktrees off `origin/main`, remove & prune immediately after deploy, deploy via `scripts/deploy.sh` (which verifies commit ancestry, `2/2` machines, `/readyz`, and SHA-256 parity across all 8 served static helpers/guides), and preserve strict `regents.sh` vs. `chainagent.ai` audience/`@authority` isolation and fail-closed `503` DB-fault behavior.
- **Contract & usage-rules integrity:** Keep `priv/static/regent-services-contract.openapiv3.yaml` in sync with routes and never edit inside `<!-- usage-rules-start -->` … `<!-- usage-rules-end -->` (enforced by `make check`).

<!-- usage-rules-start -->
<!-- usage_rules-start -->
## usage_rules usage
_A config-driven dev tool for Elixir projects to manage AGENTS.md files and agent skills from dependencies_

## Using Usage Rules

Many packages have usage rules, which you should *thoroughly* consult before taking any
action. These usage rules contain guidelines and rules *directly from the package authors*.
They are your best source of knowledge for making decisions.

## Modules & functions in the current app and dependencies

When looking for docs for modules & functions that are dependencies of the current project,
or for Elixir itself, use `mix usage_rules.docs`

```
# Search a whole module
mix usage_rules.docs Enum

# Search a specific function
mix usage_rules.docs Enum.zip

# Search a specific function & arity
mix usage_rules.docs Enum.zip/1
```


## Searching Documentation

You should also consult the documentation of any tools you are using, early and often. The best 
way to accomplish this is to use the `usage_rules.search_docs` mix task. Once you have
found what you are looking for, use the links in the search results to get more detail. For example:

```
# Search docs for all packages in the current application, including Elixir
mix usage_rules.search_docs Enum.zip

# Search docs for specific packages
mix usage_rules.search_docs Req.get -p req

# Search docs for multi-word queries
mix usage_rules.search_docs "making requests" -p req

# Search only in titles (useful for finding specific functions/modules)
mix usage_rules.search_docs "Enum.zip" --query-by title
```


<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
[usage_rules:elixir usage rules](deps/usage_rules/usage-rules/elixir.md)
<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
[usage_rules:otp usage rules](deps/usage_rules/usage-rules/otp.md)
<!-- usage_rules:otp-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
[phoenix:phoenix usage rules](deps/phoenix/usage-rules/phoenix.md)
<!-- phoenix:phoenix-end -->
<!-- phoenix:ecto-start -->
## phoenix:ecto usage
[phoenix:ecto usage rules](deps/phoenix/usage-rules/ecto.md)
<!-- phoenix:ecto-end -->
<!-- usage-rules-end -->

<!-- BEGIN REGENT ROLLOUT REVIEW -->
## Code Review Rules

### Human and agent guidance drift

For every code review, read `.agents/skills/rollout-guidance-check/SKILL.md` and assess the diff's guidance
impact, even when no prose files changed. Trace affected behavior into public docs,
product/developer Skills, human-to-agent prompts, tooltips and other UI copy,
WebMCP/MCP schemas and descriptions, CLI help/errors/examples, OpenAPI, manifests
and generated or bundled copies. Shared behavior starts in ash-template and its
libraries; inspect affected consumers when available.

Report concrete mismatches introduced or made relevant by this change, with the
failing user/agent action and exact source locations. Distinguish source, packaged,
published and deployed versions; name missing cross-repository or live evidence.
Preserve dated history and avoid cosmetic findings. Do not inflate severity or
claim that no findings proves complete coverage. This is read-only review: never
sign, pay, activate earnings, publish or deploy to test an instruction.
<!-- END REGENT ROLLOUT REVIEW -->
