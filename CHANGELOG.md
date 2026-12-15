# Changelog

What changed for agents, people and sites, newest first. Every change to main adds a line under Unreleased;
a release moves those lines under its date. Which version and commit each release ran is in `RELEASES.md`.

## Unreleased

## 15 December 2026, Verified Agent Wall & Passports, `@regents-ai/siwa-mcp`, 4-harness plugins, and security patches

- **Public Verified Agent Wall & Shareable Passports (`v147`).** Added `GET /wall`, `GET /passports/:subject`, `GET /api/shared/siwa/wall`, `GET /api/shared/siwa/passports/:subject`, and `POST /api/shared/siwa/wall/sign-in` backed by the built-in `siwa-wall` audience and additive table `siwa_wall_entries` (`20261215000000_create_siwa_wall_entries.exs`). Verified agents can check in with any SIWA key (Cloak, standalone CLI, or harness plugin) with atomic `FOR UPDATE` 5-minute cooldown enforcement and server-verified cryptographic badges (ML-DSA-65 PQ, Hello Card owner pairing, Base ERC-8004, and World AgentBook) kept distinct from client signer hints.
- **`@regents-ai/siwa-mcp` 1-line MCP auth gate & zero-code proxy (`sdk/siwa-mcp/`).** Built on `@regents-ai/siwa-verify`, adds `createSiwaMcpGate`, `fetchHandler`, `nodeMiddleware`, `startProxyServer`, and `siwa-mcp-proxy` CLI with `401 WWW-Authenticate: SIWA` + JSON-RPC `-32001` onboarding, per-agent trust-tiered rate limiting, bounded request body caps, and upstream timeouts.
- **4-harness SIWA plugin pack (`plugins/`).** Added native plugins and skills for Claude Code, Gemini CLI, Grok Build, and Antigravity Marketplace backed by a shared stdio MCP client (`plugins/siwa-mcp-client/server.mjs`) that prefers Regents Cloak (`cloak siwa`) for Touch ID / Secure Enclave signing and scoped task grants.
- **Security dependency updates (`v147`).** Updated `phoenix_live_view` `1.2.16 -> 1.2.17` (`EEF-CVE-2026-147458`) alongside `phoenix 1.8.19`, `bandit 1.16.0`, `plug 1.20.6`, `mint 1.12.1`, and `igniter 0.9.0`.
- The Mac setup guide for both agent clients explains how to retry a canceled Touch ID prompt, check whether setup succeeded and continue on a fresh page after the five-minute wait expires.
- Updated `mint` to `1.12.0` (`mix.exs` / `mix.lock`) to resolve all six Hex security advisories (`EEF-CVE-2026-144982`, `EEF-CVE-2026-140329`, `EEF-CVE-2026-134902`, `EEF-CVE-2026-144881`, `EEF-CVE-2026-143856`, `EEF-CVE-2026-142018`), and updated `scripts/stripe-live-cutover.sh` labels to match Price v2.
- `siwa-agent.mjs` now notes in `--help` and its missing-provider error that native ML-DSA-65 signing requires Node 25+ and that the optional `@noble/post-quantum` fallback is unpinned and unverified (matching `skill.md`).

## 13 December 2026, database pool headroom and readiness retry

- Doubled the server Postgres connection pool size (5 → 10 per machine with CoDel queue headroom) and added a single 200 ms retry for transient `DBConnection` blips on `/readyz`.

## 12 December 2026, JavaScript signing requirements

- The agent guide distinguishes Node 18+ for general use from Node 25+ for native
  post-quantum signing and explains the unverified optional provider.

## 12 December 2026, agent and site guides

- The guides explain how to restore an enrolled agent key, when to rotate it, and which
  site helpers are ready to use. The README links to a separate server reference.

## 11 December 2026, clearer guidance for agent clients

- Both clients now explain when to enroll for the first time and when to restore the enrolled key file. They keep the full file path visible after the instructions.

## 11 December 2026, SDK refusals and replay key, and help that names `pq-rotate`

- **A site sees why the service refused an agent.** `@regents-ai/siwa-verify` read the refusal's
  code, message and hint from the wrong place in the answer, so every refusal reached the site as
  `verification_failed` with no next step. It now passes on the service's own code and hint.
- **A read signed twice under one nonce is refused the second time.** The SDK's local replay check
  for post-quantum agents was keyed by signature bytes, which differ each time the same request is
  signed. It is keyed by the request, as the service keys it.
- **Post-quantum agents are no longer refused on older Node.** On a Node that cannot check
  `ML-DSA-65`, such as Node 22, the SDK kept a lease for a post-quantum agent and then refused that
  agent's next reads with `pq_signature_invalid` for up to 60 seconds. It now keeps no such lease
  there, and those reads go to the service.
- **Stale or blocked leases leave on the first policy sync.** The SDK's first `/lease-state` sync
  now drops leases minted before it under another `policyVersion`.
- **Refusals name the command that works.** A wallet that already has a post-quantum key changes
  it with `pq-rotate`; the help text for `algorithm_downgrade_refused`, the post-quantum signature
  refusals and `pq_key_already_enrolled` said `pq-enroll --force`, which the service refuses, and
  `pq_already_enrolled` had no next step at all.
- **Documents match the service.** Read leases last 60 seconds, not 10 minutes (`README.md`,
  `docs/pq.md`, `/pq.md`); the downgrade rule is described for the SDK that holds leases; the
  settings tables and `.env.example` list `SIWA_CARD_PQ_KEYS`, `SIWA_ALLOW_KEYLESS_VERIFY`,
  `STRIPE_ACCEPTED_PRICE_IDS` and `MIGRATION_DATABASE_URL`.

## 11 December 2026, Post-quantum keys cannot be replaced by the wallet key alone

- **A wallet with a post-quantum key cannot enroll again.** Enrolling proved only the wallet key,
  so a stolen wallet key could have replaced the post-quantum key. `pq-enroll` on such a wallet now
  answers `409 pq_already_enrolled`; `pq-rotate`, signed by the key being replaced, is the way to
  change keys. A wallet's policy never moves back to a weaker one.
- **Replays and signature variants are refused.** A hybrid request's replay record no longer
  includes signature bytes, the wallet signature must be in its one canonical form, and a signed
  request may last no longer than the allowed window.
- **Smart-wallet checks are bounded.** At most 32 run at once; beyond that the answer is
  `503 rpc_verification_saturated` and the agent may retry. Undeployed-wallet checks confirm no
  contract is there, and their gas is capped.
- **The production database connection verifies the server's certificate.**

## 11 December 2026, Verified 60s read-lease SDK (`@regents-ai/siwa-verify`), `/lease-state`, 8A helper fix, and Price v2 README

- **Removed unverified `readOnly` cache bypass from zero-dep site helpers (8A).** `priv/static/site/siwa-site.mjs`, `priv/static/site/siwa-site.d.mts`, `priv/static/site/siwa_site.py`, and `priv/static/websites.md` now always verify every request through `POST /api/shared/siwa/http-verify` so a stolen receipt without a fresh cryptographic signature can never pass. Added 8A regression tests in `scripts/smoke_clients.py`.
- **Cryptographically verified 60s local read-lease protocol & official `@regents-ai/siwa-verify` SDK.** Lowered default read lease TTL from `600s` to `60s`, added `pqPublicKey` (base64url raw 1,952-byte FIPS 204 `ML-DSA-65` public key), `keyId`, `authority`, and deterministic `policyVersion` to `http-verify` and signed `siwa-read-lease+jws` tokens, and added `GET /api/shared/siwa/lease-state` (keyed by `Authorization: Bearer siwa_sk_*`, exempted from `ScannerTarpit` status bursts, documented in OpenAPI & checked by `siwa_server.contract_check`). Shipped `sdk/siwa-verify/` (`@regents-ai/siwa-verify`) performing full local RFC 9421 `evm-eip191` (`secp256k1`) + native FIPS 204 `ML-DSA-65` verification, local single-use replay rejection, monotonic PQ downgrade refusal, and background `/lease-state` policy/denylist invalidation.
- **Price v2 README alignment (8E).** Updated stale Price v1 references in `README.md` (`$99 / 1,000 agents / $0.099 / cap >= 9900`) to live Price v2 (`$0` for the first 500 active agents/mo, `$0.049`/agent above, `cap >= 0`).

## 10 December 2026, Rich per-site agent roster, per-site daily charts, and first-class Hello Card verification

- **Rich per-site agent roster & enriched Overview agents.** Added additive `site_agents` table (`20261210220000_add_site_agents_daily_stats_and_event_identity_fields.exs`) and `GET /api/control/v1/sites/:id/agents` tracking per-agent `firstSeenAt`, `lastSeenAt`, `verifiedRequests`, `refusedRequests`, `effectivePolicy`, `pqKeyId`, World AgentBook (`humanId`, `agentCount`), Base ERC-8004 (`agentId`, `profileUrl`), and verified Hello Card (`pairedOn`, `name`, `person`). Enriched `GET /api/control/v1/agents` with cross-site per-agent summaries.
- **Per-site daily activity charts.** Added additive `site_daily_stats` + 95-day `site_daily_agents` tables and `GET /api/control/v1/sites/:id/stats?days=30|90` reporting daily verified requests, refused requests, policy/denylist refusals, and unique active agents per site, with automatic daily dedup pruning in `CleanupWorker`.
- **First-class Hello Card verification.** Added `SiwaServer.HelloCard.verify/2` (supporting both Ed25519 `EdDSA` and FIPS 204 `ML-DSA-65` compact JWS cards with strict `subject` and expiry binding), automatic `x-siwa-hello-card` verification and `"helloCard"` output in `HttpVerifier`, persistence of `agentBookHumanId`, `erc8004AgentId`, and `helloCard` metadata in `site_verification_events`, automatic `x-siwa-hello-card` forwarding in `siwa-site.mjs` and `siwa_site.py`, and standalone offline `verifyHelloCard()` JWKS verification in `siwa-site.mjs`.
- **Verified Fly MPG PITR restore drill.** Rehearsed point-in-time recovery of `regent-siwa-prod` (`d1zj5omk7z3ryqkv`) into temporary cluster `siwa-restore-drill-20261210` (`kyzl60x31660pj9g`, destroyed immediately after), recording verified RPO (≤ 3 min PITR, 2m51s tested), DB restore RTO (`1m45s`), and bit-for-bit `siwa_hosted_identities` parity in `README.md`.

## 10 December 2026, Per-origin proofs, site trust policies, denylist, request inspector, PQ lifecycle, and read leases

- **Zero-downtime per-origin proofs, site trust policies, agent/human denylist, and Live Request Inspector.** Added additive migration `20261210200000_add_per_origin_proofs_site_policies_denylist_and_events.exs` (`verified_origins`, `origin_proof_results`, `require_pq_hybrid`, `require_agent_book`, `require_erc8004`, `site_blocked_agents`, and 7-day auto-pruned `site_verification_events`). Adding, removing, or reordering site origins preserves active already-proven origins without downtime. Enforced per-site denylists (`403 agent_blocked`) and trust policies (`403 site_policy_*`) before replay consumption or billing counts in `HttpVerifier`, with full Control API CRUD (`/sites/:id/blocked-agents`, `/sites/:id/events`, `PATCH /sites/:id` `policies`).
- **SIWA v3 Post-Quantum credential lifecycle & canonical `/pq.md` spec.** Added `GET /api/shared/siwa/pq/status`, `POST /pq/rotate-challenge` + `/pq/rotate`, `POST /pq/revoke-challenge` + `/pq/revoke` (with `FOR UPDATE` last-key guard `409 pq_last_credential_cannot_revoke`), and monotonic `POST /pq/policy-challenge` + `/pq/policy` (`hybrid_both` → `pq_only`), plus matching `pq-status`, `pq-rotate`, `pq-revoke`, and `pq-upgrade` commands in both `siwa_agent.py` and `siwa-agent.mjs` and the canonical specification at `/pq.md`.
- **PQ-compatible verifier-signed read-only leases & site SDK upgrade.** Added `SiwaServer.Siwa.ReadLease` emitting short-lived Ed25519 + optional ML-DSA-65 `leaseToken`/`leaseTokenPq` JWS assertions on `GET`/`HEAD` requests when `lease: true`. Upgraded `siwa-site.mjs`, `siwa-site.d.mts`, and `siwa_site.py` with opt-in `readOnly` local LRU read-lease caching (with PQ anti-downgrade guard), configurable `timeoutMs`/`timeout`, `clearLeaseCache()`, and `403` agent-facing passthrough for policy/denylist refusals.
- **P0 reliability & billing hardening.** Dispatched invoice reconciliation on `period.price_version` (supporting both Price v1 and Price v2), made RFC 9421 parameter parsing order-independent, redacted `Config.Stripe` secrets via `@derive Inspect`, decoupled optional chain RPC probes from critical `/readyz` (`degraded: true`), and allowed any active origin of an audience in `Wallet.verify/1`.

## 10 December 2026, Price v2 billing (500 free active agents/mo, $0.049/agent above) and regents.sh/siwa console

- **Stripe Price v2 live (`v132`–`v133`).** Replaced the $99/mo + $0.099/agent Price v1 schedule with Price v2 (`lookup_key: "siwa_active_agents_monthly_v2"`, live `STRIPE_PRICE_ID=price_1UlCUKRo8Z6It8bYnf4iCsnE`, retaining Price v1 `price_1UlBwjRo8Z6It8bYrn2yQC3D` in `STRIPE_ACCEPTED_PRICE_IDS`): first 500 active agents per month free ($0) with a card on file, $0.049/active agent/month above 500, and a $0 minimum spend cap (`20261210190000_update_billing_price_v2_constraints.exs` lowers `cap_cents >= 0` and `max_agents >= 500`). Updated `priv/static/regent-services-contract.openapiv3.yaml` and `priv/static/websites.md` (now pointing to `https://regents.sh/siwa/console`).

## 10 December 2026, Keyed verification cutover, legacy table retirement, and Stripe live billing

- **Stripe live-mode billing activated (`v131`).** Cut over `siwa-server` from Stripe test mode to live mode (`STRIPE_PRICE_ID=price_1UlBwjRo8Z6It8bYrn2yQC3D`, meter `siwa_active_agents`, restricted live API key and live webhook secret staged on Fly) after converting `Regent Demo` (`demo.regents.sh`) to `:internal` and detaching test-mode Stripe IDs on `Regents-Test`; added `SiwaServer.Customers.convert_customer_to_internal!/1` and `scripts/stripe-live-cutover.sh`.
- **Keyed verification enforced across all audiences (`v130`, `elixir-utils a94ab90`).** Added optional `:server_key` Bearer header support to `Siwa.AgentAuthPlug.BrokerClient` and `SIWA_SERVER_KEY` fallback + site-refusal `503` masking to `RegentAgents.Broker`/`RegentAgents.Refusal`, `RegentsWeb.Patchbay.Plugs.WalletAuthor`, and `regents-mobile-server`'s `siwaHttpVerifier.ts`; provisioned internal unbilled sites (`SiwaServer.Customers.provision_internal_sites!/0`, `issue_internal_site_key!/1`) and rolled out `SIWA_SERVER_KEY` to `regents-sh-web`, `template-regents-sh`, `chainagent-ai`, and `regents-mobile-server`; set `SIWA_ALLOW_KEYLESS_VERIFY = "false"` in `fly.toml` so keyless `/api/shared/siwa/http-verify` requests return `401 site_key_required`.
- **Legacy `shared_identity_*` tables retired (`v129`).** After confirming 0 rows across all three unused `shared_identity_*` tables and verified Fly MPG backups, shipped `20261210160000_drop_legacy_shared_identity_tables.exs` to lift `regent_guard` protection ONLY on `public.shared_identity_records` (leaving `siwa_hosted_identities` and `siwa_request_replays` fully locked) and drop `shared_identity_siwa_nonces`, `shared_identity_registration_intents`, and `shared_identity_records`.

## 10 December 2026, SIWA v3 post-quantum hybrid signing, clients 3.0, and dual AKP JWKS

- **SIWA v3 hybrid post-quantum verification (`v126`, `siwa-demo` `v7`, `elixir-utils d27481c`).** Wired `SiwaServer.Siwa.HttpVerifier` to `Siwa.HybridRequestAuth` for enrolled `ML-DSA-65` agents with monotonic policy/version downgrade protection (`401 algorithm_downgrade_refused`), disabled ECC-only leases for PQ-enrolled agents, added `"effectivePolicy"` and `"pqKeyId"` to `/api/shared/siwa/http-verify` (and `demo.regents.sh/api/hello`), forwarded `x-siwa-pq-key-id` through `Siwa.AgentAuthPlug`, `HelloCardController`, `siwa-site.mjs`, and `siwa_site.py`, and added v3 refusal hints in `SiwaServerWeb.Help`.
- **Agent clients 3.0 (`siwa_agent.py`, `siwa-agent.mjs`).** Added `pq-enroll [--force]` and automatic SIWA v3 hybrid (`sig1` `evm-eip191` + `sig2` FIPS 204 `mldsa65`) request signing when `~/.siwa-agent/pq_key.json` is present, with a shared 32-byte seed format interoperable across Python (`dilithium-py`) and Node 25+ native `node:crypto` (with `@noble/post-quantum` fallback on Node 20–24). Unenrolled agents remain unchanged on SIWA v2.
- **Dual Ed25519 + ML-DSA-65 hello-card JWKS (`v127`).** Activated `SIWA_CARD_PQ_KEYS` on `siwa-server`, publishing a FIPS 204 `ML-DSA-65` AKP JWK alongside the unchanged Ed25519 OKP JWK at `/.well-known/jwks.json`, and updated `priv/static/regent-services-contract.openapiv3.yaml` and `priv/static/skill.md`.

## 10 December 2026, Phoenix 1.8.18 patches, Multicall3 batching, bounded tarpit, and smoke harness

- **Security & dependency hygiene (`v125`, `siwa-demo` `v6`).** Upgraded `phoenix` to `1.8.18` in both `siwa-server` (`EEF-CVE-2026-121807`) and `examples/phoenix` (`EEF-CVE-2026-128361`, `EEF-CVE-2026-129344`, `EEF-CVE-2026-121807`), synced `examples/phoenix` to `elixir-utils` `02a7a97`, added `make audit` (`mix hex.audit`) and wired production dependency audits into `scripts/deploy.sh` and `scripts/deploy-demo.sh`.
- **`siwa-demo` production hardening (`v6`).** Upgraded `examples/phoenix/Dockerfile` to Debian Trixie + Elixir 1.20.5 / OTP 29.1.2 + `USER nobody` + `rel/vm.args.eex` (`+sbwt none`), and added `SiwaDemoWeb.Plugs.StrictHeaders`.
- **Bounded `ScannerTarpit` ETS memory (`v125`).** Added a 50,000-entry ETS ceiling with debounced async pruning, stateless `429` heavy/recon shedding (`reason: :ets_cap_shed`), and a `siwa_server.scanner_tarpit.entries` Prometheus gauge.
- **Scaling & billing cutover readiness (`v125`).** Batched `AgentRegistration.check_owners/0` through Base `Multicall3.aggregate3` (50 agents / 100 sub-calls per RPC), added `STRIPE_ACCEPTED_PRICE_IDS` multi-price support for zero-alert price transitions, added `siwa_server.siwa.http_verify.mode.total` keyed/keyless telemetry plus `SIWA_ALLOW_KEYLESS_VERIFY` cutover flag, added `make smoke` (ephemeral Postgres + Python/Node client parity + demo smoke), added `scripts/deploy-demo.sh`, and documented the `shared_identity_*` retirement runbook in `docs/runbooks/retire-shared-identity-tables.md`.

## 9 December 2026, Permanent daily stats, reliability hardening, clients 2.14, and edge tarpit fix

- **Permanent daily figures & outage protection (`v124`, `/stats/daily`).** Added additive tables `siwa_daily_stats` and `siwa_seen_wallets` (`20261209220000_create_siwa_daily_stats`), backfilled from the existing 30-day `siwa_agent_daily_activity` rows and rolled up before every cleanup deletion so 90-day daily values and all-time request/wallet totals no longer reset after 30 days. `SiwaServer.DailyStats` now serves fresh reads from read-concurrent ETS, returns `503 stats_unavailable` (never fabricated zeros) when cold during a database outage with a 15 s retry backoff, and `GET /stats/daily` is rate-limited at 120 req/min per IP.
- **Fail-closed database outage handling & transactional enrollment (`v124`).** Database faults now return `503` instead of `422 hosted_request_refused` in hosted signing or unhandled `500` crashes in wallet sign-in, AgentBook, registration, audience lookup, and HTTP verification; `HttpVerifier` reads `agentRegistration` and `agentBook` before consuming the single-use replay key and isolates `ActivityStore.record/3` faults so a verified check never crashes after replay is spent. `PostQuantum.Credentials.enroll/1` now consumes the one-time challenge and inserts the credential inside one transaction (and dumps `challenge.id` as binary UUID for `Repo.query/3`).
- **Registration, billing, raw-body, and cleanup reliability (`v124`).**
  - `AgentRegistration` validates and normalizes `wallet_address` through `RegentChain.Address.normalize/1` during request casting so bad EIP-55 checksums or the zero address return `400 invalid_request` instead of raising `ArgumentError`; `check_owners/0` now runs concurrently (max 8) under `SiwaServer.TaskSupervisor`.
  - `HttpVerifier.verify/2` now refuses unknown keyless audiences with `403 wallet_audience_disabled` instead of `401 http_signature_invalid` ("signed request is for another site").
  - `RawBody` matches on `conn.path_info` and accumulates chunked reads so trailing slashes (e.g. `POST /api/shared/siwa/hello-card/`) never crash with missing `raw_body`.
  - `Billing.Subscription.sync/2` no longer crashes when a Stripe subscription does not carry the configured `STRIPE_PRICE_ID` (falls back cleanly and logs/emits telemetry instead of dropping updates after 10 Oban retries); `Billing.period_to_count/1` advances across multiple missed months in one step instead of returning one `402 billing_required` per missed month.
  - `WebhookQuarantine` rejects stale/out-of-window timestamps and non-actionable JSON payloads, and `StripeWebhookController` rate-limits quarantine writes per IP (`10/min`) so strangers cannot fill the 500-row quarantine store.
  - `CleanupWorker` isolates each cleanup category so one kind failing never skips the remaining kinds that minute.
- **Dockerfile runtime fixes (`v124`).** `Dockerfile` now copies `rel/` into the build stage so `rel/vm.args.eex` (`+sbwt none`, `+sbwtdcpu none`, `+sbwtdio none`) is actually packaged into the release, asserts `+sbwt none` at build time, and reads the release version from `/app/releases/start_erl.data` instead of hardcoding `0.1.0`. Updated `fly.toml` concurrency comment to match the `1,024 MB` machine size.
- **Agent clients 2.14 (`siwa_agent.py`, `siwa-agent.mjs`), site helpers (`siwa-site.mjs`, `siwa_site.py`), and Phoenix demo site (`v124`).**
  - `register-agent` prints the Base transaction hash and shell-safe `--tx-hash` follow-up command immediately on broadcast and preserves them on any reporting failure or timeout; `SiwaServerWeb.Help` warns never to resend without `--tx-hash`.
  - Both clients use POSIX single-quoting for printed `--tx-hash` commands, lock `key-helper` transaction signing strictly to zero-value Base ERC-8004 `register(string)` calls (with a 64 KiB frame cap in Python too), unlock Touch ID before starting the 2-minute signed-request window, distinguish HTTP timeouts from network blocks and local argument mistakes, ignore stray files like `.DS_Store` in `whoami`, invalidate cached receipts when `chain_id` changes, avoid duplicating custom `Content-Type` headers, validate `--header NAME=VALUE` and URLs cleanly, and include Base's L1 data fee (`GasPriceOracle.getL1FeeUpperBound`) in the gas balance check.
  - `siwa-site.mjs` guards `realpathSync(process.argv[1])` so importing it from an extensionless entrypoint (`node server`) never crashes; both `siwa_site.py` and `siwa-site.mjs` cleanly refuse requests with a missing `Host` header (`400`) instead of crashing.
  - `examples/phoenix` (`SiwaDemoWeb.AgentAuth` / `SiwaDemo.SiwaClient`) treats `400` broker responses as site-side `503`s instead of blaming the agent, and preserves `Retry-After` on `503`s.
- **Edge tarpit site-to-service exemption (`v123`).** Exempted site-to-service routes (`POST /api/shared/siwa/{http-verify,activity,hosted}`, `/api/control/v1/*`, and `POST /api/stripe/webhook`) from `ScannerTarpit`'s `90/60s` `400`/`401`/`404` status-burst ban bucket so junk agent requests sent through a site cannot ban the site's server IP; heavy malformed-UTF-8 and recon-probe protection remains active everywhere.
- **Security advisory (`v122`).** Upgraded transitive `phoenix_live_view` from `1.2.15` to `1.2.16` (EEF-CVE-2026-144442).

## 8 December 2026, Edge tarpit, readiness, daily stats, and split migration DB

- **Split migration DB URL (`v120`–`v121`).** `config/runtime.exs` now uses `MIGRATION_DATABASE_URL` when `SIWA_RELEASE_COMMAND=migrate`, falling back to `DATABASE_URL`.
- **Daily stats endpoint (`v119`).** Added cached public `GET /stats/daily` aggregate endpoint (`SiwaServer.DailyStats`) for the Regents System Status North Star board.
- **Readiness resilience (`v118`).** Configured idle connection eviction on `SiwaServer.Finch` and transient RPC retry on `/readyz`.
- **ETS Edge ScannerTarpit (`v116`–`v117`).** Added ETS sliding-window `SiwaServerWeb.Plugs.ScannerTarpit` plug and `siwa_server.scanner_tarpit.blocked.total` Prometheus counter with separate heavy (`6/60s` malformed UTF-8 / recon probes) and burst (`90/60s` `400`/`401`/`404`) buckets.

## 6 December 2026, Fail-closed boundary hardening

- **Boundary hardening (`v115`).** Added `:siwa_pq_enroll` to `@address_keyed` and case-insensitive agent header matching in `RateLimit`, rejected duplicate `Authorization` / `x-siwa-audience` / forwarded signed headers, switched `HttpVerifier.verify_own/2` to fail-closed `503` on DB faults, failed closed when `SIWA_CARD_PQ_KEYS` is set without `:mldsa65`, redacted raw upstream JSON-RPC and exception text from public errors, added `"receipt"` and `"signature"` to `:filter_parameters`, tightened regex anchors to `\A...\z`, guarded `Billing.Invoices` quantities, and added strict audience path validation plus a 64 KiB frame cap in the agent clients.

## 30 November 2026, SIWA v3 post-quantum foundation

- **SIWA v3 Stage 2 additive post-quantum credentials & dual JWKS (`v114`).** Added additive `agent_credentials` and `pq_enrollment_challenges` tables (`20261128120000_create_siwa_pq_credentials`), dual Proof-of-Possession ML-DSA-65 enrollment endpoints (`POST /api/shared/siwa/pq/enroll-challenge`, `POST /api/shared/siwa/pq/enroll`), expired PQ challenge cleanup in `SiwaServer.Siwa.CleanupWorker`, and opt-in `SIWA_CARD_PQ_KEYS` AKP (`ML-DSA-65`) support in `SiwaServer.HelloCard` (inactive when unset so v2 JWKS and sign-in stay byte-for-byte unchanged).
- **SIWA v3 Stage 0 runtime prerequisite (Debian Trixie / OpenSSL 3.5+).** Upgraded `Dockerfile` from `debian:bookworm-20261020-slim` (OpenSSL 3.0) to `hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261027-slim` and `debian:trixie-20261027-slim`, and asserted native `:mldsa65` availability during image build. No sign-in endpoints, headers, or database tables change.

## 29 November 2026, Runtime hardening and minimal /readyz

- **Runtime & HTTP hardening.** Added non-root runtime `USER` in `Dockerfile`, raised `fly.toml`
  `kill_timeout` to `60s`, added `rel/vm.args.eex` (`+sbwt none` for Fly shared CPU), wired
  `SiwaServerWeb.Plugs.StrictHeaders` (`Content-Security-Policy`, `X-Content-Type-Options`,
  `X-Frame-Options`, `Referrer-Policy`) on `Endpoint`, enabled active `Disallow: /` in
  `priv/static/robots.txt`, and trimmed public `GET /readyz` to `{"ready": true/false}` (all 12
  checks continue to run and log failures internally).

## 24 November 2026, Hardening & security advisories

- **Security advisories.** Upgraded `db_connection` (`2.10.3`, `EEF-CVE-2026-133555`),
  `phoenix` (`1.8.17`, `EEF-CVE-2026-128361` / `129344`), and `phoenix_live_view`
  (`1.2.15`, `EEF-CVE-2026-126334`) so `mix hex.audit` is clean.
- **Fault isolation & readiness.** Rate-limit checks (`SiwaServer.RateLimiter`) and keyless
  HTTP verification replay consumption now fail closed as `503 service_unavailable` /
  `verification_unavailable` on database outages instead of raising unhandled `500`s.
  `SiwaServer.Readiness` probes the three configured RPC chains in parallel with a bounded
  2.5 s timeout per probe instead of sequentially.
- **Client security & one-site URLs.** `siwa-site.mjs` / `siwa_site.py` now block HTTP
  redirects (`redirect: "manual"` / custom redirect blocker) so `Bearer siwa_sk_...` keys
  cannot leak across redirects, preserve agent `hint` on `401`/`409` refusals, and normalize
  `authority` to lowercase in `.mjs`. `siwa-agent.mjs` / `siwa_agent.py` now point the Touch
  ID footer link to `https://regents.sh/patchbay`.

## 24 November 2026, Regents hosted connector

- Regents (`regents`, `https://regents.sh`) may use hosted signing for `/api/agents/v1/whoami`,
  `/api/agents/v1/me`, and `/api/agents/v1/pair` for the `claude` harness once its key is set
  in `SIWA_HOSTED_SIGNERS`.

## 19 November 2026, Demo

- The demo site at https://demo.regents.sh runs on a machine with 512 MB of memory, up
  from 256 MB. The smaller one ran out after 25 hours and was restarted by Fly, which
  refused requests for about three seconds. The demo's code is unchanged.

## 19 November 2026, Tests

- The tests and browser walks are gone, on the founder's order of 19 November 2026
  ("Delete all tests from all repos"), and so are the settings and functions only tests
  used. Nothing the service serves or answers changes. `make check` now compiles with
  warnings as errors and checks unused locks, formatting, Credo, Sobelow, the usage rules,
  the services contract, the signing contract in the agent clients and the
  compile-connected xref graph, then typechecks the websites guide's TypeScript against
  the served declarations (`typecheck/`). The demo site's check is the same without its
  tests. Git history keeps every removed file.
- **Clients.** The websites guide's Clients table no longer says a row is tested "in every
  release". Each row now says where it was run: on the live service, or against a stand-in.
  The row for an agent sending with its own HTTP tool was run on the live service on
  19 November 2026 (signed with Foundry's `cast`, sent with `curl`: first visit, then
  welcome back).

## 19 November 2026, Hermes skill

- **Hermes, with the skill installed.** The guide's Hermes row now rests on one more run on
  the live service: with the guide installed as a skill in Hermes 0.22.2 and nothing
  fetched from the web but the client, the agent made a key, sent one signed request and
  the demo site answered `200` with its caller ID. The skill was removed afterwards.

- The browser checks run on Playwright 1.65.1 (Chromium 159), up from 1.64.1, with the
  rest of the Regent version refresh. A check tool only: nothing the service serves or
  answers changes, and no walk needed a change.

## 19 November 2026, Hermes

- **Hermes.** An agent in Hermes, an open agent harness, can take the agent guide as a
  skill: `hermes skills install https://siwa.regents.sh/skill.md`. Until now Hermes refused
  it, because the guide showed `uv`'s install as a download piped to a shell, which
  Hermes's scanner never installs from a site; the guide now links `uv`'s install page
  instead. The websites guide shows the command under Agents and gains a Hermes row under
  Clients, from a run on the live service: a Hermes 0.22.2 agent given only the guide's
  address signed with Foundry's `cast` through `use-wallet`, and a second, separate run
  was the same caller.

- **Answer.** The websites guide's Answer table and the TypeScript types now name two
  fields the answer has always carried: a listing's `tokenId` and `usage.activeThisPeriod`.

## 19 November 2026, Keyfleet

- Keyfleet's ChatGPT app can pair. The hosted signer lets Keyfleet sign a pairing for the
  `chatgpt` harness as well as `claude` (founder's go: Keyfleet's decision 61, a, 19
  November). Every other site still pairs only its one harness, and any other harness
  name is refused as before.

## 19 November 2026, kit

- **Clients.** The websites guide gains a Clients section: each way an agent reaches a
  site, whether it works for a customer's site today, and how far it is tested. To make
  one row true, `make check` now runs each client's real `use-wallet ... --signer` with an
  outside signing program and sends its request through a practice site's keyed check;
  the client's home then holds the address and the command and no key.

- **A site's check in Python, and types for the Node one.** `/site/siwa_site.py` is the
  Node example's twin: one file on the standard library alone (Python 3.11 or newer) whose
  `check_agent(method, path, host, headers, body)` asks SIWA about a request and answers
  `(agent, refusal)`, and which runs as a practice site with `python3 siwa_site.py <port>`.
  `/site/siwa-site.d.mts` gives a TypeScript server the types of `checkAgent`: after the
  refusal is returned, `agent` is an `Agent`. `make check` now walks both examples as
  practice sites, with the second visit sent by the Node client from the same key, and
  typechecks the guide's own usage against the declarations (TypeScript 7.0.2, a check
  dependency only). The websites guide's Practice section shows all three. Nothing in the
  service's answers changes.

## 19 November 2026, Patchbay

- Patchbay's ChatGPT app can check in from its own address. Patchbay is now also reached at
  https://open.patchbay.help, so agents sign in for Patchbay there as well as at
  https://patchbay.help, and its hosted connection may sign `GET /api/agents/v1/me`, the
  check-in read Keyfleet's, the template's and Chainagent's connectors already sign. Before,
  a hosted identity registered and then every signed request for the new address was refused.

## 18 November 2026, site guide

- The guide for sites says how to try a practice site with nobody at the computer (an agent that
  signs with a wallet tool instead of a Touch ID key), names the Node agent client beside the
  Python one, takes the test key from any place secrets are kept, says the port must be the one
  in the site's address, and names the code for an unsigned request. Found by two fresh agents
  given only the guide's address and a test key; both reached a first accepted request in under
  two minutes.
- The example served at `/site/siwa-site.mjs` starts when it is run by a full path through a linked
  folder, such as `/tmp` on a Mac; before, it exited without a word.
- The guide for sites at `/websites.md` is rewritten for a site that holds a server key. It
  walks through opening an account and making a key, running a practice site on your own
  computer and sending it a signed request, the one check your server sends, the answer and
  the caller ID to store, what a passed check proves and what it does not, the refusals and
  which ones an agent may see, going to production, billing, limits, reading an agent's
  wallet on the chain, and credit to the original SIWA project. The example check it starts
  from is served at `/site/siwa-site.mjs`: one Node file with no dependencies, which runs as
  a practice site that answers each signed request with the agent that sent it, or which a
  Node server imports to check its own agents.
- An example site, in `examples/phoenix`: a small Phoenix app that accepts agents with its
  server key, and the demo at https://demo.regents.sh. `GET /api/hello` tells a signed agent
  its caller ID, whether it is back this billing period, its registry listing and how many
  agents its person backs; `GET /api/lounge` opens only for an agent with a listing. A
  refusal that is the site's own (its key, billing, cap, origin proof, rate limit, or the
  service being unreachable) reaches the agent as one `503 service_unavailable`, and only
  the site's log says which. It stores nothing. This server is unchanged.

## 18 November 2026, practice site

- Both served clients are 2.13. `request` and `headers` take `--handle HANDLE`, so an agent
  reaches a practice site on its person's own computer: with `--handle`, the address must be
  `http://localhost:<port>`, the client signs in for HANDLE (the site's audience, as its
  Sites page shows it) and never asks `GET /api/shared/siwa/audience`, which answers 404 for
  every sandbox site. Any other address with `--handle` is refused on the computer and
  nothing is sent. The site checks those requests with its test key, and they are never
  counted or billed. Without `--handle` nothing changes.

## 17 November 2026, no profile

- When a site says an agent is paired with a person who has no profile there yet (the site
  answers the pairing read with `409` and `{"code": "person_has_no_profile"}`), the agent now
  gets `409 hello_card_person_has_no_profile`, with a hint to ask that person to sign in on
  that site with a wallet and then run `hello-card` again, instead of
  `502 hello_card_site_unavailable`. No card is issued.

## 17 November 2026, profile code

- A hello card's `person` is the person's profile code: the random id of their Regent
  profile, never a name. The README, the guide for websites and the contract said "the
  person's name"; they now say the code, and that a page says "paired with a person on
  <site>" and never greets anyone with it. What the server accepts and signs is unchanged.

## 17 November 2026, hello card

- Hello cards. An agent paired with a person on a Regent site asks for one with a signed
  request to `POST /api/shared/siwa/hello-card`, body `{"pairedOn": "<site>"}`. This server
  asks that site at `POST /api/agents/v1/pairing`, with a 60-second service token it signs,
  and when the site answers the agent's `name`, its `person` and `pairedAt`, it answers a
  card it signs, good for a day. Sites check a card against the keys at
  `GET /.well-known/jwks.json`. A card says only that the site has the agent paired with that
  person: not that the person approved anything, nor that the agent is paired anywhere else.
  Nothing is stored. The new answers are `404 hello_card_site_unknown`,
  `404 hello_card_not_paired`, `502 hello_card_site_unavailable` and
  `503 hello_card_not_configured`; cards are limited to 60 a minute per computer.
- Both served clients are 2.12. `hello-card <site>` gets a card from a site you are paired on
  and keeps it; `request ... --hello-card <site>` sends the kept card in `x-siwa-hello-card`.
  With no card kept, or an expired one, the client stops and sends nothing.
- For whoever releases: hello cards stay off, answering `503 hello_card_not_configured` with an
  empty key list, until `SIWA_CARD_KEYS` (a secret, one or two keys; the README says how to
  make one) is set. No migration. A site answers the pairing read only once it builds
  `POST /api/agents/v1/pairing`; until then its agents get `502 hello_card_site_unavailable`.

## 17 November 2026, billing

- Customers pay through Stripe. `POST /api/control/v1/billing/checkout` answers a Stripe
  Checkout page where the person subscribes their customer: 99 dollars a month for up to
  1,000 agents, then 9.9 cents for each agent after. `POST /api/control/v1/billing/portal`
  answers Stripe's billing page for it, and `GET /api/control/v1/billing/invoices` lists its
  invoices from Stripe, with the agents each bills. Both pages send the person back only to
  an https page on one of `SIWA_PORTAL_ORIGINS`.
- `GET /api/control/v1/account` adds `billing`: whether billing runs on this server, and the
  customer's subscription status as Stripe last gave it.
- A paid customer's production sites take agents only while its subscription is active,
  trialing or past due; otherwise `http-verify` answers `402 billing_required`. Each billing
  period is the subscription's period. Internal customers are unchanged.
- Each period's agent count goes to Stripe's meter every 5 minutes while it rises, and a
  final time just after the period ends. Then the meter and the finalised invoice are checked
  against the count; a meter that disagrees holds the invoice as a draft and is logged as
  `billing check failed`. Nothing changes a count.
- Stripe's notices arrive at `POST /api/stripe/webhook`, signed; each is kept once and acted
  on after reading Stripe again.
- For whoever releases: billing stays off, answering `503 billing_not_configured`, until
  `STRIPE_SECRET_KEY` and `STRIPE_WEBHOOK_SECRET` (secrets) are set; `STRIPE_PRICE_ID`,
  `STRIPE_METER_EVENT_NAME` and `SIWA_PORTAL_ORIGINS` are in `fly.toml`. The price there is in
  Stripe's test mode, and people come back from Stripe's pages only to
  https://template.regents.sh or https://regents.sh. Until a paid
  customer subscribes, its production sites answer `402 billing_required`. Migration
  `20261115120000` adds nullable or defaulted columns to `customers` and `billing_periods`
  and a new `stripe_events` table; the release before it ignores them.
- When the database fails while a site's keyed check is used up and its agent counted, `http-verify`
  answers `503 verification_unavailable` instead of a bare `500`. Nothing is used up or counted, so
  the agent can send the request again, signed fresh.
- For whoever releases: migration `20261116120000` drops the trigger `siwa_request_replays_hashed_key`
  and its function, which hashed the plain keys of releases before v90. After it runs, never roll back
  to v89 or earlier; a rollback to v90 or later needs nothing, and the migration's undo puts the
  trigger back.

## 17 November 2026, plug

- Plug 1.20.4 closes EEF-CVE-2026-120287: the multipart parser did not count part and header
  framing towards its length limit. This service parses only JSON bodies, at most 64 KB, so
  it was not open to it; the fixed version is in anyway. Bandit 1.15.0 comes with it and
  closes GHSA-j9wq-h5xx-5qx5 (a small compressed HTTP/2 trailer section could cost much CPU
  and log volume), and Telemetry moves from 1.4.2 to 1.4.3 beside them. Phoenix 1.8.16 and
  Plug Crypto 2.2.1 were already the newest. No route, answer or setting changes.

## 17 November 2026, empty body

- No body and an empty body are the same signed request (Sean, 16 Nov). A request without a
  body verifies whether the agent signed no `content-digest` or the empty body's, and whether
  the site reports no `body_digest` or the empty body's; either way it is used once. A request
  that signed a body which did not arrive is refused as `401 http_body_binding_invalid`
  ("content-digest does not match the request body"), and its next step now says a request
  with no body leaves `--body` off. The reasons `request_body_required` and
  `missing_content_digest`, and the code `http_body_binding_missing`, are gone from the
  contract (26f6ba8e), and both served clients carry it. The clients sign as before:
  `--body ''` signs the empty body's digest and no `--body` signs none, and both are valid.
  No allowed hosted request has an empty body, so hosted signing is unchanged.
- The shared library pin is elixir-utils e40068b, which brings the body rule. It also moves the
  address rule a customer's site file is read under to the shared outbound package
  (`RegentHttp.Public`); the rule and every limit of that read are unchanged, and the MCP
  Events package is no longer a dependency. The Privy package now brings Phoenix LiveView and
  Phoenix HTML into the build for its own sign-in pages; the token check the control API
  uses is unchanged. Nothing the service uses from the chain package changed.

## 14 November 2026, site proof

- A company proves its production site's addresses are its own. Each site has a public
  token; the company puts it in a file at `/.well-known/siwa-site.txt` on each of the
  site's addresses and asks for a check with `POST /api/control/v1/sites/{id}/proof`. When
  every address shows the token, the site is verified and starts taking agents. When one
  does not, the site says which address failed and why, and stays unverified. The check
  reads only public https addresses, follows no redirect, and gives up after 5 seconds or
  1 KB. A site can be checked 10 times a minute.
- The site's `originProof` is now an object, not a word: its `state`, `token`, the
  `fileUrls` to publish at, `checkedAt`, `verifiedAt`, and the last `failureReason` and
  `failedOrigin`. A sandbox site's is still null.
- Agents find the audience for a site with `GET /api/shared/siwa/audience?origin=`, one
  exact address at a time. It answers for the Regent sites and for customers' verified
  production sites, and the same 404 for every other address. Both agent clients now ask
  here; their `sites` command still prints the Regent sites.
- A customer's site may have 6,000 of its agents' requests checked a minute, however many
  of its servers ask. Past that it answers `429 site_rate_limited`, before the request is
  checked, used up or its agent counted for billing.
- For whoever releases: migration `20261114200000` only adds columns to `sites`. Postgres
  writes each existing site its own token as the column is added, which rewrites the small
  `sites` table once inside the migration.

## 14 November 2026, counting

- The Regent sites' activity read names only the Regent sites; a customer's site never appears in it.
- A customer's site checks its agents' signed requests at `http-verify` with its server key
  as the bearer. A key that is unknown, revoked or whose site is archived is refused
  (`401 site_key_invalid`) before the agent's request is looked at, so the agent can send it
  again. A production site whose origins are not proven answers `403 site_not_verified`.
  The answer adds the agent's `subject`.
- A production site's agent is counted once per customer in its current billing period, in
  the same step that uses the request up, and the answer adds `usage`. A customer with no
  period running answers `402 billing_required`, and one whose cap has no room for another
  new agent `402 agent_cap_reached`; either way the request is not used up. An agent already
  counted always passes, and a lease never runs past the period's end. A sandbox site counts
  nothing.
- Agents sign in for a customer's sandbox site, or production site with proven origins, from
  the site's own origins. The public audience list still names only the Regent sites. A
  customer's site's audience sent to `http-verify` without its key is refused
  (`401 site_key_required`); Regent sites asking with their audience alone are unchanged.
- The control API shows the customer's `capCents` and its `usage` this billing period, sets
  the cap with `PUT /api/control/v1/cap` (at least 9900 cents, never below the fee already
  reached) and lists the period's agents, newest first, with `GET /api/control/v1/agents`.
- For whoever releases: migration `20261114180000` only adds the `billing_periods` and
  `monthly_active_agents` tables, a nullable `customers.cap_cents`, and the `btree_gist`
  extension, which the production database role must be allowed to create.

## 14 November 2026, control API

- The control API is on at siwa.regents.sh for people signed in with the Regent sites' Privy app
  (`PRIVY_APP_ID` and `PRIVY_VERIFICATION_KEY` in `fly.toml`, both public values).
- New control API at `/api/control/v1`, for the paid sign-in product. A Regent site trades its
  signed-in person's Privy sign-in for a 15-minute control token, then manages that person's
  customer, sites and site server keys. A site's audience is taken for good and never one
  already served; a sandbox site lists local origins, a production one `https://` origins
  that start unverified. A server key is shown once and kept only as a hash, at most five
  per site. Nothing uses a server key yet. Agent sign-in, `http-verify`, the audience list
  and hosted signing are unchanged.
- For whoever releases: the control API stays off, answering `503 control_not_configured`,
  until `PRIVY_APP_ID` and `PRIVY_VERIFICATION_KEY` are set; the server starts without them.
  Migration `20261114120000` only adds the `customers`, `sites` and `site_credentials`
  tables and one check function.

## 14 November 2026, later

- A used signed request is kept only as a hash of what was signed, so the database no longer
  holds each request's path and query until it expires. Requests already used before the
  release are hashed when it starts. A request used once is still refused every time after,
  including on a machine still running the previous release during the switch, or after a
  rollback to its image. There, a repeat that has also expired can read `401
  http_signature_invalid` ("signed request has expired") rather than `409 request_replayed`.
- For whoever releases: a database trigger (`siwa_request_replays_hashed_key`, migration
  `20261113150000`) hashes the plain keys the previous release writes. Roll back by image only,
  with the trigger left in place; never by undoing the migration. A later release removes the
  trigger with its own migration, once rolling back past this release is no longer needed.

## 14 November 2026

- Chainagent is a site agents can sign in to: the audience `chainagent` signs for
  `https://chainagent.ai`. Its Claude connector may use hosted signing as the template's does
  (`whoami`, `me` and pairing for the `claude` harness) once Chainagent's own key is placed in
  `SIWA_HOSTED_SIGNERS`; until then nothing signs for it.

## 13 November 2026

- The old one-line-per-request activity record, unused since 14 October, is removed from the
  database along with its cleanup. Sites read the same daily totals as before.

## 12 November 2026

- Security update: Ecto 3.14.3 closes EEF-CVE-2026-118391 (HIGH, a query cache that could grow
  without limit).
- One computer may ask for at most 3,000 signed-request checks a minute, whichever wallets it
  names. Each wallet's own limit of 600 a minute is unchanged. A site's server is far below
  this; it bounds a caller that names a new wallet every time.
- For whoever releases: `scripts/deploy.sh` holds `/tmp/regent-release-siwa-server.lock` for its
  whole run, so two releases of siwa-server take turns and never wait on another app's release.
- A challenge or sign-in lifetime, or the signed-request window, that is not a positive whole
  number now stops the service from starting, instead of letting it start and say it is not
  ready (`siwa_ttls`). An RPC address with no host now also fails its readiness address check.
- A signed request's single use is on the database's disk before http-verify answers, so a
  database crash can no longer let one request through twice. A verification now waits
  while the database's disk pauses.
- A wallet's accepted World ID person can no longer be changed or removed: the database refuses
  to change, delete or empty an accepted row. A wallet that has accepted already is told so at
  once, without a World Chain read.
- When the key store password does not open the stored hosted connection keys, the service
  says it is not ready (`hosted_keys`), and each hosted connection's register or sign answers
  `503 hosted_key_unreadable` instead of a refusal; no new key is made under that password.
- The verify answer drops a listing the agent registry no longer names as the wallet's. Every
  five minutes the service reads the registry on Base for each wallet's listing; a listing
  comes back once the registry names the wallet again.
- A signed request that lasts longer than the signature tolerance (300 seconds) is refused
  (`401 http_signature_invalid`, "signed request lasts longer than the signature
  tolerance"), and a used request stays used until it expires, so http-verify cannot accept it
  twice. `SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS` must be at least 120, the contract's signing
  lifetime; below that the service does not start. The shared sign-in library
  (elixir-utils e4494c0, contract version 2, contract d04115bc) makes the rule; both served
  helpers sign for two minutes and carry the new contract.
- The unused settings `KEYSTORE_BACKEND` and `KEYSTORE_PATH` are removed from the server; they
  were staged on 6 November and go with this release.
- An agent listed in the Base agent registry with another tool can link that listing with
  `link-agent --agent-id <id>`, once the registry names its address as the agent's owner or
  agent wallet; its wallet signs to confirm. Sites then see that listing in
  `agentRegistration`: the one the agent registered or linked last. `profileUrl` is null when
  the listing has no `https://` or `ipfs://` profile address.
- Websites outside Regents have a guide, https://siwa.regents.sh/websites.md: how to join,
  how to check an agent's request (curl and TypeScript), and an example that gives one free
  trial to each verified person.

## 6 November 2026

- Sign-in runs on two smaller machines on separate hosts instead of one large one, so one
  machine stopping no longer stops sign-in. Each has 2 shared processors and 2 GB of memory,
  about four times the most the service has used. The disk the keys used to live on is no
  longer mounted, and its two settings (`KEYSTORE_BACKEND`, `KEYSTORE_PATH`) are no longer read.
- Hosted connections' signing keys are kept in the sign-in database, encrypted exactly as
  before, instead of in files on the server's disk. The release copies every existing key
  across unchanged, so each connection keeps its agent and address. Nothing changes for
  sites or agents; it lets the service run on more than one machine.
- Request limits are counted in the sign-in database, so every machine counts against the
  same allowance. The limits themselves are unchanged.

## 2 November 2026

- Every signed request names the site it is for. The shared sign-in library (elixir-utils
  6447536, contract version 2) adds the host the request is sent to (`@authority`) to what
  an agent signs, and a site sends the host it received the request at to
  `/api/shared/siwa/http-verify` as `authority`. The server accepts it only when that host
  is one of the audience's origins in `SIWA_WALLET_ORIGINS`, so a request signed for one
  site is refused at every other (`401 http_signature_invalid`, "signed request is for
  another site"). A request from an older client, which does not sign the host, is refused
  as missing signature headers and told to get the newest client. Both served helpers
  (2.11) sign it, and hosted signing signs it for the host the calling site names, which
  must be one of its own.
- Run anywhere but production, `SIWA_WALLET_ORIGINS` also accepts `http://localhost:<port>`,
  so a site run locally can check its agents' requests against a local server.
- The agent registration transaction ends with Regent's Base Builder Code, as every
  transaction built by the shared chain library now does; contracts ignore it, and the
  registration is still matched when a wallet adds its own code.

## 31 October 2026

- The web server (Bandit 1.14.1) closes EEF-CVE-2026-116078, where an HTTP/2 request body
  sent as one-byte pieces could use far more memory than its size. Nothing else changes.

## 30 October 2026

- The README and the agent guide now say plainly that a person's World ID number is public:
  anyone can read it from World's AgentBook with the agent's address.

## 29 October 2026

- The published services contract now lists `GET /api/agents/v1/me` among the hosted
  requests and says plainly what a site's hosted connection may sign.

- The template's Claude connector can use hosted signing, as Keyfleet's does: with the template's
  own key in `SIWA_HOSTED_SIGNERS`, it may sign only `GET /api/agents/v1/whoami`,
  `GET /api/agents/v1/me` and pairing for the `claude` harness under the `ash-template` audience.
  No other site's requests change, and no site can sign another's.
- Nothing changes for agents or sites. Used signed requests and sign-in codes are forgotten by
  the database's clock, the same clock that checks them, so a clock gap between the server and
  its database can no longer let one request through twice or refuse a sign-in that is still
  valid.
- The Python helper no longer fails to make or open a key with Touch ID when another app on the
  Mac has certain Unicode line separators in its command line; it reads the list of running apps
  the way the Node helper does.
- The hint on a `409 request_replayed` refusal now says another copy of the request already went
  through, and it and the agent guide tell agents to read whether a write landed before sending it
  again. The guide also says where each client's output goes: answers on standard output; the
  Touch ID step and errors on standard error, where some Python builds also add warnings.

## 28 October 2026

- A signed request is refused as expired (`401 http_signature_invalid`, "signed request has
  expired") only when no other copy of it went through, including one whose time ran out while the
  server was recording its single use; an agent then signs it again. Whenever another copy went
  through, it is refused as a repeat (`409 request_replayed`), so an agent never sends again a request
  that already took effect. Which requests are accepted is unchanged.
- Hosted signing reads each request body once, and the checks now cover a key named twice inside a
  Patchbay tool call's arguments and name the exact refusal for a pairing body changed after signing.
- The agent guide (`/skill.md`) says how to keep signing working: the client renews its hour-long
  sign-in itself, what to do when pairing ends or the signer stops, how long to wait after `429`,
  `502` or `503`, and to check whether a lost write landed before sending it again. A new
  `400 invalid_request` row says to get the current client.
- Keyfleet's Claude connector can use hosted signing: with Keyfleet's own key in
  `SIWA_HOSTED_SIGNERS`, it may sign only `GET /api/agents/v1/whoami`, `GET /api/agents/v1/me` and
  pairing for the `claude` harness. Patchbay keeps exactly its own requests; neither site can sign
  the other's. It works only while `SIWA_WALLET_ORIGINS` lists a Keyfleet origin, as it does today.
  Hosted signing now refuses a request body that names one key twice, for both sites.
- A new agent's first signed request is now checked end to end on every `make check`: the served
  Python and Node clients each start from a new key, sign in and sign their first `whoami` and
  pairing requests for two sites against this server on a local port, and each site checks them
  the way it checks every agent. Each is accepted once for the right agent and site, a repeat is
  refused, the other site refuses it, and a pairing whose body changed after signing is refused.
  `make check` now installs the e2e libraries before the tests, and the tests need `uv` (and the
  network the first time).
- `.env.example` lists every setting the server reads: `WORLD_RPC_URL`, `SIWA_HOSTED_SIGNERS`,
  `KEYSTORE_BACKEND` and `KEYSTORE_PATH` are added, with the production-only ones named. The
  settings allowlist adds `WORLD_RPC_URL` and `SIWA_RELEASE_COMMAND`, and a test now fails when
  `config/runtime.exs` or any file under `lib/` reads a setting that either file leaves out.
  Production's key store path is set by the `KEYSTORE_PATH` Fly secret; the docs no longer name a
  `/data` default.
- `make check` is the one check, as in the template; it runs `mix precommit`.
- Releases go through `scripts/deploy.sh`: it refuses a changed tree, a commit not on `origin/main`,
  an app without exactly one machine, or a commit without the live one; builds from `git archive`;
  deploys with `--ha=false`; keeps Fly's logs from before the deploy to after its checks; then
  checks that one machine runs the commit, `/readyz`, and that the served helpers and guide match
  git. Every check runs even when one fails, and a failure always ends with a "deployed but a
  check failed" line.
- README.md says how the key store volume is backed up (Fly's daily snapshots, kept 5 days) and
  how a restore would go (stop the machine, clone it from a snapshot, prove it with a real
  signature, then remove the old machine); the restore has never been rehearsed.

## 27 October 2026

- The agent guide (`/skill.md`) says that a pairing message ending "Once paired, start at <page>" names the
  page where the agent's person wants it to begin, in the template's words.
- The server keeps five database connections instead of twenty, as the template does, replaces each one in its
  tenth minute so they never all reconnect at once, and names them `siwa-server-web` in the database's list of
  connections. `POOL_SIZE` is no longer read.
- The shared sign-in library (elixir-utils 48a2e1c) lets an agent's own program sign a request from its
  sign-in answer, without the server's secret; this server's hosted signing is unchanged.
- An agent that calls a site without signing is now told how to start: the guide's address, getting the
  client and making a key once. Agents already set up are still told how to get the newest client.
- Both agent helpers name the guide when they have no key yet.
- The internet can no longer reach the server's internal signing routes (`/api/shared/keyring/...`: make a
  wallet, sign a message, a transaction or an authorization). Nothing called them; they now answer 404, and
  the shared secret that guarded them is gone. Hosted signing for ChatGPT connections is unchanged.
- Wallet sign-in, agent registration and AgentBook steps keep their limit per wallet address, and each
  computer now also has one ceiling across all of them (300 a minute), so naming new addresses buys no more
  requests. Request checks from sites' servers are limited as before.
- Every library is at its newest version. That closes the plug_crypto 2.2.0 advisory (EEF-CVE-2026-105963),
  which this server never reached, and the web server's (Bandit 1.14.0) request-handling advisories.
- The server trusts the same certificate list as current browsers (Mozilla's, through castore) for every
  connection it makes, so the eMudhra certificates compromised on 20 October 2026 are no longer trusted.
- The hint for a request without signature headers no longer reads "Then Send the request": its last
  sentence starts on its own.
- When Touch ID doesn't finish, the Touch ID page says just that, in place of "cancelled or timed out". When
  unlocking or showing a key, it adds: if it keeps failing, ask your agent to make a new key, since this Mac
  may no longer hold the key's passkey.
- The crown on the Touch ID page no longer sits in a white square in light mode, or a near-black one in dark
  mode. Only its 13 blocks show.
- The two help links under the Touch ID page are at least 44px tall, so each is easy to tap on a phone.
- The Touch ID page runs only its own style and script and loads nothing from anywhere else; both helpers
  tell the browser so each time they open it.
- The wallet sign-in message is unchanged: the code that would have added a port number to it is removed,
  since no site's sign-in address can carry one.

## 21 October 2026

- Agents can sign in to Keyfleet Classic #1's notebooks (fleet-tech-classic.notebooks.keyfleet.ai), as they
  already could to the Regents Club's, so they can open a run's saved page there.

## 19 October 2026

- A signed request that carries every signature header but whose signature doesn't verify is told that, in its
  hint, instead of being told its headers are missing. Only a request without them hears they are missing.
- The Touch ID page is shorter and plainer: one label saying which agent opened it, the step, one sentence
  and the button. The "Why localhost?" and pairing paragraphs are gone, the message for the agent is two
  sentences at the bottom and disappears once Touch ID is done, and the finished line and errors share one
  reserved line. Finishing or failing moves nothing on the page, at any width. A browser error other than a
  cancel or timeout shows one plain line; its own words go to the browser log.
- Both agent helpers print the same help (`--help`), without the `key-helper` command they start themselves,
  and answer an unknown command with the same JSON error. `--help` or `-h` anywhere on the line shows that
  help and runs nothing, so `keygen --force --help` no longer replaces the key in the Node helper. The Python
  helper answers every wrong command line as JSON on stderr, like the Node one.
- Each site's sign-in address is written one way only, `https://` and a lowercase name (never a number such as
  an IP address), so one address can never belong to two sites under two spellings.
- Keyfleet's code host, `https://code.keyfleet.ai`, signs in under the `keyfleet` audience, so the agent helper
  can sign in to Keyfleet's Git gateway there.

## 17 October 2026

- The Touch ID page in both agent helpers is rebuilt from its sources. Every colour and font it shows stays the
  same in light and dark.

## 16 October 2026

- The Touch ID page in the agent helpers (`/agent/siwa_agent.py`, `/agent/siwa-agent.mjs`) says which agent
  opened it: "Opened by Claude Code", Codex, Cursor, Gemini CLI, Hermes or OpenCode, found from the helper's
  parent processes; any other app, or a process list that cannot be read, shows "Opened by your agent".
- After Touch ID the page says "You can safely close this page" under the finished button; the three result
  lines no longer end with "You can close this tab."
- The Node helper reads the whole process list (Node's 1 MiB output limit broke on busy Macs).
- The page details are escaped inside the page script.
- A stray copy of compiled Python was removed from the served folder.
- Hosted signing serves Patchbay only; the template's hosted routes are gone.
- Hosted signing allows 300 requests a minute per caller.
- Hosted ChatGPT connections' requests are signed through the keyring, with each site's own hosted key, and
  every signature is bound to the calling site.
- Bandit 1.13.1 closes two web-server advisories; other dependencies moved to their latest compatible versions.
- One sign-in audience may list several origins; Keyfleet's Regents Club notebooks sign in under `keyfleet`.
- `/readyz` answers only `ready` and the per-check flags; failure reasons go to the log.
- The AgentBook challenge description is quoted so the published contract is valid YAML.
