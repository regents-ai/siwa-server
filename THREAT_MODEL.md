# SIWA Server Threat Model

> **Living security specification for `regents-ai/siwa-server` (`https://siwa.regents.sh`).**
> Every pull request modifying `lib/siwa_server/post_quantum/`, `lib/siwa_server/siwa/`, `lib/siwa_server_web/plugs/`, `fly.toml`, or `Dockerfile` must either update this document or explicitly record `Threat-Model: reviewed` in the pull request description or commit trailer (enforced by `.github/workflows/security-review.yml`).

---

## 1. System Overview & Trust Boundaries

`siwa-server` is the standalone Sign-In With Agent (SIWA) verification, receipt issuance, post-quantum credential lifecycle, Hello Card JWKS, and customer metering service for Regents sites and third-party sites.

### Deployment & Transport Boundary
- **Edge & Transport:** Served behind Fly.io's HTTPS proxy (`force_https = true`, `Host: siwa.regents.sh`). Edge TLS negotiates TLS 1.3 with hybrid post-quantum key exchange (`X25519MLKEM768`, `TLS_AES_256_GCM_SHA384`). `SiwaServerWeb.Plugs.StrictHeaders` enforces HSTS, `Content-Security-Policy`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, and `Referrer-Policy: no-referrer`.
- **Stateless Compute & Plane Separation:** Two HA Fly machines in `iad` (`1 shared CPU`, `1024 MB RAM`, concurrency `soft_limit = 150`, `hard_limit = 200`, `SIGTERM` + `60s` graceful drain). All durable auth, replay, PQ policy, and billing-period state lives in PostgreSQL. Hot-path verification reads route through `SiwaServer.VerifyPlane` (isolated from `SiwaServer.ControlPlane`), `SIWA_RUNTIME_PLANE` (`all` | `verify` | `control`) allows horizontally scaling verification replicas with Oban queues disabled, and `SiwaServer.TelemetryBuffer` coalesces non-critical observability writes in bounded memory with graceful drain on `SIGTERM`.
- **Container Hardening (`Dockerfile`):** Multi-stage build pinned by SHA-256 digest (`hexpm/elixir` 1.20.5 / OTP 29.1.2 on Debian Trixie with OpenSSL 3.5+). Runtime runs as non-root `USER nobody`. Build halts immediately if `:mldsa65` is missing from `:crypto.supports(:public_keys)` or if `+sbwt none` is missing from `vm.args`.
- **Database Isolation:** Dedicated `regent-siwa-prod` Fly Managed Postgres cluster, separate from `regents-sh-web`. `SiwaServer.DatabaseConfig` strictly enforces TLS `:verify_peer` with CAStore hostname verification on all non-local connections, requires the `pgbouncer.*` pooled host for runtime (`:prepare, :unnamed`), and routes migrations to `direct.*` only.
- **Database Role Separation:**
  - `siwa-runtime` (`DATABASE_URL` on `siwa-server`): DML-only runtime privileges; `siwa-server` holds **zero** `schema_admin` or DDL database credentials.
  - `siwa-migrate` (`MIGRATION_DATABASE_URL` on ephemeral zero-machine `siwa-server-migrator` app, invoked exclusively by `scripts/deploy.sh` with `SIWA_RELEASE_COMMAND=migrate`): runs additive schema migrations and exits immediately.
  - `regent_guard` database locks protect critical tables (`siwa_hosted_identities` and `siwa_request_replays`) against accidental `DELETE`/`TRUNCATE`/drop outside scoped migrations.

### Trust Boundaries

| Boundary | Untrusted Input | Enforcement Layer |
| --- | --- | --- |
| Public Internet -> Fly Edge -> `siwa-server` | Raw HTTP requests, paths, queries, `x-siwa-*` headers | `ScannerTarpit` (pre-parser ETS shedding), `RateLimit` (bounded ETS hot buckets + DB cross-machine outbound/quarantine buckets), `RawBody` (bounded body capture) |
| Agent -> `siwa-server` (`/wallet/*`, `/pq/*`, `/hello-card`, `/wall/sign-in`) | Wallet addresses, EIP-191/ERC-1271/ERC-6492 & ML-DSA-65 signatures, RFC 9421 envelopes | `Siwa.Wallet`, `Siwa.Challenge`, `PostQuantum.Credentials`, `PostQuantum.Lifecycle`, `Siwa.HttpVerifier.verify_own*` |
| Relying Site -> `siwa-server` (`/http-verify`, `/lease-state`, `/activity`, `/hosted`) | `Authorization: Bearer siwa_sk_*`, forwarded signed headers, `body_digest` (never raw request bodies) | `VerifyPlane.site_for_key/1`, `SIWA_ALLOW_KEYLESS_VERIFY=false`, 3-stage `Siwa.HttpVerifier` (`Verify.Authenticate` -> `Verify.Commit` -> `Verify.PostEffects`) |
| Human Operator -> Control API (`/api/control/v1/*`) | Privy-exchanged control session token | `ControlConfigured`, `ControlPerson`, `BillingConfigured`, `ControlPlane`, `ControlPlane.SiteProof` / `SiteFile` SSRF guard (`RegentHttp.Public`) |
| Stripe -> Webhook (`/api/stripe/webhook`) | Raw webhook payload + `Stripe-Signature` | Raw body HMAC verification, `WebhookQuarantine` (IP rate-limited `10/min`), idempotent `stripe_events` ledger |
| `siwa-server` -> Ethereum / Base RPC | On-chain `eth_getCode` / `isValidSignature` / `Multicall3` responses | `RpcBulkhead` (32 concurrent slots), `0x1e8480` gas cap, `@multicall3` factory rejection, redacted public error messages |

---

## 2. Cryptographic Authentication & Post-Quantum Lifecycle

### SIWA v2 Classical Authentication
- **EOA (`secp256k1` `EIP-191`):** Verifies RFC 9421 HTTP message signatures (`sig1`) over `@method`, `@path`, `@authority`, `x-siwa-receipt`, `x-key-id`, `x-timestamp`, `x-agent-wallet-address`, `x-agent-chain-id`, plus `content-digest` when a body is present. Enforces canonical `v` (`[0, 1, 27, 28]`) and EIP-2 low-`s` malleability protection, and requires `expires - created <= tolerance` (default `120s`).
- **Smart Wallets (`ERC-1271` & `ERC-6492`):** Falls back to on-chain contract verification only when EOA recovery does not match, isolated behind the lock-free 32-slot `SiwaServer.RpcBulkhead` (returns `503 rpc_verification_saturated` when saturated so RPC slowness cannot exhaust BEAM schedulers or database connections). Enforces `eth_getCode` checks for `ERC-6492` undeployed wallets, rejects `@multicall3` as a factory, caps gas at `0x1e8480`, and redacts raw upstream RPC errors before responding.
- **Per-Site Audience & `@authority` Isolation:** Receipts (`siwa_wallet_receipt` HMAC-signed with `SIWA_RECEIPT_SECRET`) bind `sub`, `key_id`, `chain_id`, and `aud`. Signed requests must match an active origin authority of the site (`regents.sh` requests cannot be replayed against `chainagent.ai` or any other site). Duplicate `Authorization`, `x-siwa-audience`, or forwarded SIWA headers are strictly rejected.

### SIWA v3 Post-Quantum Hybrid Auth (`FIPS 204 ML-DSA-65`)
- **Dual Signatures & Key Binding:** Enrolled subjects sign with both `sig1` (`evm-eip191`) and `sig2` (`mldsa65`, 1,952-byte public key, 3,309-byte signature) covering `x-siwa-pq-key-id` alongside all base components and matching `created`, `expires`, and `nonce`.
- **Monotonic Policy Lattice (`ecc_only < hybrid_both < pq_only`):**
  - Stored in `siwa_pq_subject_policies` (`SiwaServer.PostQuantum.SubjectPolicy`) keyed by CAIP-10 subject (`eip155:<chain_id>:<wallet_address>`) and locked with `SELECT ... FOR UPDATE` during enrollment, rotation, revocation, and policy upgrades.
  - **Downgrade Prevention:** Once a subject reaches `hybrid_both`, classical-only requests are rejected with `401 algorithm_downgrade_refused`, and classical-only re-enrollment is blocked with `409 pq_already_enrolled`.
  - **Challenge Kind Isolation:** `pq_enrollment_challenges.kind` strictly separates `enroll` from `rotate` challenges so an enrollment challenge cannot be replayed as a rotation proof.
  - **Live PQ Proof for Lifecycle Mutations:** Key rotation (`POST /pq/rotate`), key revocation (`POST /pq/revoke`), and upgrading to `pq_only` (`POST /pq/policy`) all require a fresh `ML-DSA-65` signature from an existing active PQ credential (a compromised classical key alone cannot hijack, rotate, or downgrade a PQ-protected agent).
  - **Last-Key Revocation Guard:** Revoking the final active PQ key is rejected (`409 pq_last_credential_cannot_revoke`); the agent must rotate in a replacement key first.

---

## 3. JWKS, Hello Cards & Verifier-Signed Read Leases

### Dual `OKP` + `AKP` JWKS (`GET /.well-known/jwks.json`)
- Publishes Ed25519 `OKP` public keys (`SIWA_CARD_KEYS`, `alg: "EdDSA"`, RFC 7638 thumbprint `kid`) alongside FIPS 204 `ML-DSA-65` RFC 9881 `AKP` public keys (`SIWA_CARD_PQ_KEYS`, `kty: "AKP"`, `alg: "ML-DSA-65"`).
- Startup refuses to serve with `SIWA_CARD_PQ_KEYS` configured if the Erlang/OpenSSL runtime lacks `:mldsa65`.
- **Strict Token Type Separation (`SiwaServer.HelloCard`):**
  - `siwa-service+jwt` (60s TTL, issued to a Regent site's first configured origin for `POST /api/agents/v1/pairing`) is never accepted as a Hello Card.
  - `siwa-hello-card+jws` (24h TTL, binds `cardId`, `subject`, `name`, `person` Regent profile UUID, `pairedAt`, `pairedOn`, `issuedAt`, `expiresAt`) is never accepted as a service token. No PII (email, wallet owner name, or Privy DID) is placed in cards.

### 60-Second Verifier-Signed Read Leases (`SiwaServer.Siwa.ReadLease`)
- Issued only on `GET`/`HEAD` requests when a keyed site passes `"lease": true`; writes (`POST`/`PUT`/`PATCH`/`DELETE`) never receive leases and always require remote verification.
- Lease expiry is capped at `min(now + 60s, receipt_exp, billing_period_end)`.
- `ReadLease.sign/1` emits compact JWS tokens typed `siwa-read-lease+jws`: `leaseToken` (EdDSA) plus `leaseTokenPq` (ML-DSA-65) when `SIWA_CARD_PQ_KEYS` is active.
- Claims bind `iss`, `siteId`, `aud`, `authority`, `sub`, `walletAddress`, `keyId`, `chainId`, `receiptJti`, `effectivePolicy`, `pqKeyId`, `pqPublicKey`, `policyVersion`, `hasAgentBook`, and `hasErc8004` so local verifiers (`@regents-ai/siwa-verify` or `Regents.Siwa.LocalReadVerifier`) can cryptographically check every subsequent read without downgrading policy.
- `GET /api/shared/siwa/lease-state` (key-authenticated, rate-limited `300/min`) serves live site trust policies (`requirePqHybrid`, `requireAgentBook`, `requireErc8004`), `policyVersion`, `blockedSubjects`, and `blockedHumans` so sites evict stale leases immediately when a policy changes or an agent/human is blocked.

---

## 4. Nonce & Replay Stores

- **Challenge Store (`siwa_nonces` via `SiwaServer.Siwa.Challenge`):** Single-use 16-byte random nonces scoped by a digest of `{kind, wallet, chain_id, audience}` (wallet sign-in, World AgentBook acceptance, ERC-8004 registry linking), bounded by TTL and consumed atomically on verification.
- **HTTP Request Replay Store (`siwa_request_replays` via `SiwaServer.Siwa.ReplayStore`):**
  - Stores only SHA-256 hashed keys (`h1:<hex>`) — never raw paths, queries, or `sig1`/`sig2` signature bytes.
  - Uses a single atomic PostgreSQL CTE (`clock_timestamp() AT TIME ZONE 'UTC'` + `INSERT ... ON CONFLICT DO NOTHING`) to distinguish `accepted`, `replayed` (`409 request_replayed`), and `expired` (`401 http_signature_invalid`).
  - For keyed production sites, replay consumption and monthly active-agent billing (`SiwaServer.Billing`) commit in the **same PostgreSQL transaction** (`SiwaServer.Siwa.Verify.Commit`): a billing/cap refusal rolls back the replay record, and any DB fault returns `503 verification_unavailable` without consuming the signature or counting the agent. `SiwaServer.Billing.AgentCache` (bounded per-period ETS membership cache) is populated **only after** durable commit so repeat calls from already-counted agents skip redundant `monthly_active_agents` writes without weakening cap enforcement or subscription gating.
  - **Backup Restore Invariant:** Because PostgreSQL commits to disk before `http-verify` returns `200`, a crash never loses a consumed replay key. When restoring from a point-in-time backup, operators must wait past `SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS` (default `120s`) before serving traffic so previously signed envelopes expire rather than replaying.

---

## 5. Keyed Verification, Origin Proofs & Edge Defenses

- **Mandatory `SIWA_SERVER_KEY` Authentication:** `SIWA_ALLOW_KEYLESS_VERIFY = "false"` in `fly.toml` enforces Bearer `siwa_sk_*` credentials on all active sites (`401 site_key_required` / `401 site_key_invalid`). Keys are stored hashed; revoked keys and archived sites are rejected before signature verification or billing checks.
- **Origin Verification & SSRF Defense (`SiwaServer.Customers.SiteFile`):** Production customer sites must prove ownership of each origin via `https://<origin>/.well-known/siwa-site.txt`. Outbound verification uses `RegentHttp.Public` + `Mint` (HTTPS only, public routable IPs only, zero redirects, 5s timeout, 1 KB cap) to block SSRF into Fly 6PN or link-local metadata endpoints.
- **Edge Scanner Tarpit (`SiwaServerWeb.Plugs.ScannerTarpit`):**
  - Runs before `Plug.Parsers` and `Router` with a bounded ETS table (`50,000` max entries, async debounced pruning, stateless `429` shedding when at capacity).
  - Keys callers by hashed `Fly-Client-IP` (`/64` for IPv6, never `X-Forwarded-For`, never logged or persisted).
  - Immediately rejects malformed UTF-8 paths/queries/`x-siwa-*` headers (`400`) and secret/CMS/path-traversal probes (`404`), issuing a `120s` `429` tarpit ban after `6` heavy strikes in `60s`.
  - Applies a `90/60s` `400`/`401`/`404` status-burst bucket while exempting site-to-service routes (`http-verify`, `lease-state`, `activity`, `hosted`, `control`, `stripe/webhook`) so invalid agent traffic routed through a customer site cannot ban that site's server IP. Unauthenticated `missing_key` probes on `activity` and `hosted` (absent or blank `Authorization` header) explicitly opt into status-burst strikes via `ScannerTarpit.mark_missing_key/1` and are shed with `429` on burst, while keyed site requests (both valid and `invalid_key`) stay exempt.
- **Hybrid Bounded ETS + Database Rate Limiter (`SiwaServer.RateLimiter` & `SiwaServerWeb.Plugs.RateLimit`):**
  - High-throughput verification, read, agent, and control-session buckets run in a bounded ETS store (`100,000` max entries, hashed 16-byte keys, atomic `:ets.update_counter/4`, periodic expiry sweep, shedding unseen callers with `429` at capacity rather than growing unbounded or bypassing limits): `siwa_keyed_site: 6,000/min`, `siwa_site: 3,000/min`, `siwa_http_verify: 600/min`, `siwa_computer: 300/min`, `siwa_hosted: 300/min`, `siwa_lease_state: 300/min`, `siwa_daily_stats: 120/min`, `siwa_wall_read: 120/min`, `siwa_nonce`/`siwa_verify`/`siwa_register`/`agent_book`/`siwa_hello_card`: `60/min`, `siwa_pq_enroll`/`siwa_wall_write`: `30/min`.
  - Low-volume outbound-I/O and quarantine buckets (`siwa_site_proof: 10/min`, `siwa_webhook_quarantine: 10/min`, `siwa_billing_invoices: 30/min`) remain backed by PostgreSQL so limits hold strictly across machines.
  - Returns `503 service_unavailable` with `Retry-After: 5` if the backing store is unavailable so rate limits are never bypassed during outages.
- **Secret Hygiene:** `receipt`, `signature`, and private key parameters are filtered from logs; `Config.Stripe` redacts secrets on inspect; zero `.env` or raw secrets are committed or printed.

---

## 6. Residual Risks & Operational Invariants

| Threat | Mitigation | Residual Risk / Operational Control |
| --- | --- | --- |
| Point-in-time DB restore replays recent signatures | `siwa_request_replays` commits before HTTP `200` | Wait `> SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS` (`120s`) before exposing a restored DB to live traffic |
| Compromised classical key on a PQ-enrolled agent | Monotonic `siwa_pq_subject_policies` (`FOR UPDATE`), live `ML-DSA-65` required for rotate/revoke/upgrade | Agents must keep their 32-byte PQ seed isolated; recovery requires a valid active PQ key unless manually adjudicated |
| Compromised site `SIWA_SERVER_KEY` | Scoped to a single site & its proven origins; `6,000/min` cap; immediate revocation via Control API | Site operators must rotate keys immediately on leak and monitor `/sites/:id/events` |
| Smart-wallet RPC latency / griefing | 32-slot `RpcBulkhead`, `0x1e8480` gas cap, `503 rpc_verification_saturated` | Extreme RPC spikes degrade smart-wallet verification cleanly without impacting EOA/PQ traffic |
| Supply-chain dependency advisories | Locked `mix.lock` + `mix deps.get --check-locked` in Docker, `mix hex.audit` in CI and `scripts/deploy.sh`, SHA-pinned GitHub Actions | Run `make audit` and `.github/workflows/security-review.yml` on every PR and before every release |

---

## 7. Security Review & Update Policy

1. Any PR altering cryptographic verification, PQ policy transitions, replay/nonce storage, rate limiting, tarpit rules, JWKS/leases, `fly.toml`, or `Dockerfile` must review this threat model and update affected sections (or include `Threat-Model: reviewed` when existing invariants remain unchanged).
2. Run `make check` (`mix precommit`: compiler warnings-as-errors, unused locks, formatter, Credo strict, Sobelow, usage rules, OpenAPI contract check, agent client sync, xref, TypeScript check) and `make audit` (`mix hex.audit`) before merging.
3. Production deploys must run exclusively through `scripts/deploy.sh` from a clean commit on `origin/main` and be recorded in `RELEASES.md`.
