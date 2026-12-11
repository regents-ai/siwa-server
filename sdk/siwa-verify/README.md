# `@regents-ai/siwa-verify`

Official Node.js / TypeScript verifier SDK for **SIWA (Sign-in with Agent)** with cryptographically verified 60-second local read leases.

## Why this SDK exists

The zero-dependency starter helper (`siwa-site.mjs`) forwards every request to `POST /api/shared/siwa/http-verify` so there is never an unverified cache bypass.

When your site serves high-volume authenticated reads (`GET` / `HEAD`), `@regents-ai/siwa-verify` eliminates the per-read network round trip **without weakening per-request cryptographic proof**:

1. The first read goes to `POST /api/shared/siwa/http-verify` with `"lease": true`.
2. `siwa-server` verifies the request, applies billing/policies, and returns a verifier-signed `siwa-read-lease+jws` (`leaseToken`) valid for up to **60 seconds**, containing the agent's verified identity, `effectivePolicy`, `pqKeyId`, `pqPublicKey` (raw 1,952-byte FIPS 204 ML-DSA-65 public key), and `policyVersion`.
3. For subsequent reads during that 60s window, `checkAgent(req, { readOnly: true })` **cryptographically verifies every fresh request locally**:
   - RFC 9421 signing base, covered components, timestamp/expiry window, and local replay protection
   - Classical `secp256k1` EIP-191 signature (`sig1`, for `ecc_only` and `hybrid_both`)
   - Native FIPS 204 `ML-DSA-65` signature (`sig2`, for `hybrid_both` and `pq_only`)
   - Monotonic policy enforcement (refuses PQ downgrades)
   - Live denylist & policy sync from `GET /api/shared/siwa/lease-state` (invalidates blocked subjects/humans and policy changes immediately)
4. Writes (`POST`, `PUT`, `PATCH`, `DELETE`) and smart-wallet (`erc1271` / `erc6492`) signatures always go straight to `http-verify`.
5. On a Node that cannot check `ML-DSA-65` itself (Node 22, for one), reads from `hybrid_both` and `pq_only` agents also go straight to `http-verify`; `ecc_only` reads are still checked locally.

## Usage

```js
import { createSiwaVerifier } from "@regents-ai/siwa-verify";

const verifier = createSiwaVerifier({
  key: process.env.SIWA_SERVER_KEY,
  serviceUrl: "https://siwa.regents.sh",
});

// Keep denylist and trust policies synced every 30s
verifier.startPolicySync();

export async function handleRead(request) {
  const { agent, refusal } = await verifier.checkAgent(request, { readOnly: true });
  if (refusal) {
    return Response.json({ error: refusal }, { status: refusal.status });
  }
  return Response.json({
    subject: agent.subject,
    policy: agent.effectivePolicy,
    verifiedLocally: agent.verifiedLocally,
  });
}
```
