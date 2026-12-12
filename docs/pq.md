# SIWA v3 Post-Quantum Specification (FIPS 204 ML-DSA-65)

Canonical wire, enrollment, verification, downgrade-prevention, rotation, revocation, and
read-lease specification for SIWA v3 post-quantum hybrid authentication on `siwa.regents.sh`.

> [!NOTE]
> SIWA v3 **uses FIPS 204 ML-DSA-65** (native OpenSSL 3.5+ / Erlang OTP 29 `:crypto` on the
> verifier, interop-tested with Python `dilithium-py`, Node 25+ native crypto, and Apple
> CryptoKit). Using FIPS 204 primitives is **not** a FIPS 140-3 validated module certification.

---

## 1. Cryptographic Primitives & Key Identity

| Property | Classical Layer (SIWA v2 / `sig1`) | Post-Quantum Layer (SIWA v3 / `sig2`) |
| --- | --- | --- |
| Algorithm | `secp256k1` (`evm-eip191` / ERC-1271 / ERC-6492) | FIPS 204 `ML-DSA-65` (`mldsa65`, pure mode, empty context) |
| Seed / Private Key | 32-byte secp256k1 private key | 32-byte deterministic seed (`ML-DSA.KeyGen_internal`) → 4,032-byte expanded secret key |
| Public Key | 20-byte Ethereum-compatible address (`0x…`) | 1,952-byte raw ML-DSA-65 public key |
| Signature Size | 65 bytes (`r \|\| s \|\| v`) | 3,309 bytes raw ML-DSA-65 signature |
| Key Identifier | CAIP-10 subject `eip155:<chain_id>:<0xlowercase>` | `mldsa65:<lowercase_sha256_hex(raw_1952B_public_key)>` |
| HTTP Signature Label | `sig1` | `sig2` |
| HTTP Header | `x-key-id`, `x-agent-wallet-address`, `x-agent-chain-id` | `x-siwa-pq-key-id` |

---

## 2. Enrollment (Dual Proof-of-Possession)

Enrolling a post-quantum key binds a 1,952-byte `ML-DSA-65` public key to an existing agent
subject (`eip155:<chain_id>:<wallet_address>`) and ratchets the agent's policy from `ecc_only`
to `hybrid_both`.

1. **Request Challenge:** `POST /api/shared/siwa/pq/enroll-challenge`
   ```json
   {
     "wallet_address": "0x...",
     "chain_id": 8453,
     "algorithm": "mldsa65",
     "public_key": "<base64(1952 raw bytes)>"
   }
   ```
   Returns a 5-minute single-use `nonce`, canonical `message`, derived `pqKeyId`, and
   `pqSigningPrefix` (`"siwa-v3-enroll\n"`).
2. **Submit Dual PoP:** `POST /api/shared/siwa/pq/enroll`
   - `ecc_signature`: EIP-191 `personal_sign` (or ERC-1271) over `message`
   - `pq_signature`: base64 of 3,309-byte `ML-DSA-65` signature over `"siwa-v3-enroll\n" + message`
   The server verifies **both** signatures before atomically deleting the challenge (checked
   against Postgres `clock_timestamp()`) and inserting the `agent_credentials` row with
   `policy: "hybrid_both"` and `alg_version: 1`.

---

## 3. Per-Request Signing (`sig1` + `sig2`)

Once enrolled, an agent attaches `x-siwa-pq-key-id` and signs every HTTP request under RFC 9421
Structured Fields:

- **Covered components (fixed order, plus `content-digest` whenever a body is present):**
  `("@method" "@path" "@authority" "x-siwa-receipt" "x-key-id" "x-timestamp" "x-agent-wallet-address" "x-agent-chain-id" "x-siwa-pq-key-id" ["content-digest"])`
- **Signature-Input (`x-siwa-signature-input`):**
  - In `hybrid_both`: carries both `sig1=(...)` (classical `evm-eip191`) and `sig2=(...)` (`mldsa65`).
  - In `pq_only`: carries `sig2=(...)` (`mldsa65`).
  - Both labels MUST satisfy `expires - created <= SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS` (default 120s).
  - Parameters after `label=(...)` (`created`, `expires`, `keyid`, `alg`, `nonce`) are parsed **order-independently** per RFC 9421.
- **Signature (`x-siwa-signature`):**
  - `sig1=:<base64(65B_ecc_sig)>:, sig2=:<base64(3309B_mldsa65_sig)>:`
- **Body Integrity:** Relying sites compute `body_digest` (`sha-256=:<base64(sha256(raw_body))>:`)
  locally from the exact received bytes; the body itself never leaves the relying site.

---

## 4. Monotonic Policy Lattice & Downgrade Protection

Policies form a strict monotonic lattice:

```text
ecc_only (0)  <  hybrid_both (1)  <  pq_only (2)
```

For any subject with one or more non-revoked rows in `agent_credentials`:

- `high_water_policy = max(c.policy for c in active_credentials)`
- `high_water_alg_versions[alg] = max(c.alg_version for c in active_credentials)`
- Any request presenting `ecc_only` (missing `sig2` or `x-siwa-pq-key-id`) for a `hybrid_both`
  or `pq_only` subject is refused fail-closed with **`401 algorithm_downgrade_refused`**.
- Any request presenting an unknown or revoked `x-siwa-pq-key-id` is refused with
  **`401 pq_signature_invalid`**.
- Algorithm deprecation (`deprecated_after`) emits response warnings while still accepting;
  retirement (`retired_after`) fails closed.

---

## 5. Credential Lifecycle: Status, Rotation, Revocation & Policy Upgrade

All lifecycle mutations require a live `ML-DSA-65` signature from an **existing active PQ key**
(plus classical `ecc_signature` while in `hybrid_both`), ensuring a compromised classical key
alone can never swap out or downgrade a PQ-protected agent.

| Operation | Endpoints | Security Invariant |
| --- | --- | --- |
| **Inspect Status** | `GET /api/shared/siwa/pq/status?wallet_address=...&chain_id=...` | Reports server state for comparison with the local key (`effectivePolicy`, active `pqKeyId` list, `revokedCount`). |
| **Zero-Downtime Key Rotation** | `POST /api/shared/siwa/pq/rotate-challenge` → `POST /api/shared/siwa/pq/rotate` | Requires `new_pq_signature` (`"siwa-v3-rotate-new\n" + msg`), `current_pq_signature` (`"siwa-v3-rotate-current\n" + msg`), and `ecc_signature` in `hybrid_both`. Inherits `high_water_policy` & `alg_version`. Set `revoke_previous: false` for overlap or `true` for atomic swap. |
| **Downgrade-Safe Revocation** | `POST /api/shared/siwa/pq/revoke-challenge` → `POST /api/shared/siwa/pq/revoke` | Requires a **different** surviving active `authorizing_pq_key_id` signing `"siwa-v3-revoke\n" + msg`. Refuses to revoke the last active PQ key (`409 pq_last_credential_cannot_revoke`)—rotate in a replacement key first. |
| **Monotonic Policy Upgrade** | `POST /api/shared/siwa/pq/policy-challenge` → `POST /api/shared/siwa/pq/policy` | Ratchets `hybrid_both` → `pq_only` across all active credentials after dual PoP (`"siwa-v3-policy\n" + msg` + ECC). Any downgrade request fails with `409 algorithm_downgrade_refused`. |

### Reference CLI Commands (`siwa_agent.py` & `siwa-agent.mjs`)

Check the existing identity before making any changes. Both clients accept the same
commands. For example, with the Python client already downloaded, run

```bash
uv run siwa_agent.py pq-status
```

Compare `localPqKeyId` with the server's active keys. A missing or invalid file does
not establish first enrollment. An invalid file can prevent the status check itself.
For an enrolled identity, check `SIWA_AGENT_HOME` (default `~/.siwa-agent`) and restore
a trusted copy of `pq_key.json` for that wallet and chain. Confirm the restored key is
active. If you cannot confirm this, stop and ask the owner. After an interruption,
check status before retrying.

| Goal | Choose one operation |
| --- | --- |
| First enrollment | `pq-enroll` binds the first key. `--force` cannot replace an enrolled key. |
| Change an active key | `pq-rotate` requires the enrolled file and revokes the previous key by default. |
| Keep both active during a transition | Use `pq-rotate --keep-previous` instead of the default rotation. |
| End the overlap | Confirm the new key is active, then use it to authorize `pq-revoke --pq-key-id ID` with the old key's ID. |
| Require PQ-only policy | `pq-upgrade` is a separate, irreversible decision. |

---

## 6. PQ-Compatible Read-Only Leases & Dual JWKS

- **JWKS (`GET /.well-known/jwks.json`):** Publishes Ed25519 (`kty: "OKP"`) signing keys and,
  when `SIWA_CARD_PQ_KEYS` is enabled, FIPS 204 `ML-DSA-65` (`kty: "AKP"`, `alg: "ML-DSA-65"`)
  keys using RFC 7638 thumbprints as `kid`.
- **Verifier-Signed Read Leases (`"lease": true` on `GET` / `HEAD`):**
  When a keyed site passes `"lease": true` on a read-only request, `siwa-server` returns
  `leaseExpiresAt` (capped at `min(now + 60s, receipt_exp, billing_period_end)`) plus a compact
  JWS `leaseToken` (`typ: "siwa-read-lease+jws"`, and optional `leaseTokenPq`) binding
  `siteId`, `aud`, `sub`, `receiptJti`, `effectivePolicy`, and `pqKeyId`.
- **Downgrade protection in the [Node verifier source](https://github.com/regents-ai/siwa-server/tree/main/sdk/siwa-verify).**
  `@regents-ai/siwa-verify` is unpublished on npm.
  When `readOnly: true` hits a cached lease for a `hybrid_both` or `pq_only` agent, the SDK
  **requires** the incoming request to present the exact leased `x-siwa-pq-key-id` and `sig2=`
  in both `x-siwa-signature-input` and `x-siwa-signature`, and refuses an ECC-only request
  itself with `401 pq_signature_required`. The zero-dependency helpers (`siwa-site.mjs`,
  `siwa_site.py`) hold no lease: they send every request to `siwa-server`, which returns
  `401 algorithm_downgrade_refused`.

---

## 7. Compatibility & Production-Tested Matrix

| Client / Relying Site Combination | Behavior | Production Status |
| --- | --- | --- |
| SIWA v2 agent (EOA secp256k1) → v2 or v3 site | Verified under `effectivePolicy: "ecc_only"`. | Live production-tested |
| SIWA v3 agent (`hybrid_both`, EOA + ML-DSA-65) → site forwarding `x-siwa-pq-key-id` | Verified under `effectivePolicy: "hybrid_both"`. | Live production-tested |
| SIWA v3 agent (`hybrid_both`) → legacy site omitting `x-siwa-pq-key-id` | Refused fail-closed (`401 pq_signature_invalid` / `algorithm_downgrade_refused`); update site helper to forward `x-siwa-pq-key-id`. | Live enforced |
| SIWA v3 agent (`pq_only`) → site forwarding `x-siwa-pq-key-id` | Verified under `effectivePolicy: "pq_only"`, `verificationMethod: "mldsa65"`. | Live supported |
| Smart-wallet agent (ERC-1271 / ERC-6492) | Verifier supported via chain RPC; not yet live-client tested end-to-end. | Verifier-implemented |

---

## 8. Deterministic Cross-Runtime Test Vectors

Implementers verifying ML-DSA-65 compatibility across Erlang/OpenSSL 3.5+, Python (`dilithium-py`),
Node 25+ (`node:crypto`), and Apple CryptoKit should verify against these exact derivations:

1. **Deterministic Seed → `pq_key_id` Derivation:**
   - Input 32-byte seed: `000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f` (hex)
   - KeyGen: FIPS 204 `ML-DSA.KeyGen_internal(seed)` (pure ML-DSA-65, PKCS#8 seed prefix `3034020100300b060960864801650304031204228020`)
   - Public key length: `1952` bytes
   - `pq_key_id`: `"mldsa65:" + lowercase_hex(SHA-256(public_key_1952B))`
2. **Domain-Separated Signing Prefixes (UTF-8 exact byte concatenation `prefix || message`):**
   - Enrollment PoP: `"siwa-v3-enroll\n"` (`736977612d76332d656e726f6c6c0a`)
   - Rotation (new key PoP): `"siwa-v3-rotate-new\n"`
   - Rotation (current key authorization): `"siwa-v3-rotate-current\n"`
   - Revocation (surviving key authorization): `"siwa-v3-revoke\n"`
   - Policy Upgrade (`hybrid_both` → `pq_only`): `"siwa-v3-policy\n"`
3. **Per-Request RFC 9421 Signature Base (`sig2`):**
   - Exact RFC 9421 §2.5 signature base over covered components `("@method" "@path" "@authority" "x-siwa-receipt" "x-key-id" "x-timestamp" "x-agent-wallet-address" "x-agent-chain-id" "x-siwa-pq-key-id")` (plus `"content-digest"` when non-empty body), followed by `"@signature-params": (...)` with `alg="mldsa65"`, `keyid="<pq_key_id>"`, `created=<unix>`, `expires=<unix>`, `nonce="<hex>"`.
   - Signed with pure FIPS 204 `ML-DSA-65` (`ctx = ""`), producing `3309` raw bytes wrapped as `sig2=:<base64>:` in `x-siwa-signature`.
4. **Live Conformance Suite:**
   - Run `make smoke` in [`regents-ai/siwa-server`](https://github.com/regents-ai/siwa-server) to execute full cross-runtime enrollment, hybrid request signing, rotation, revocation, monotonic upgrade, and downgrade-refusal verification across Erlang/OpenSSL, Python, and Node.
