# `@regents-ai/siwa-verify`

This Node.js / TypeScript verifier is available as source only. The package is unpublished
on npm. For a single-file integration, use the [Node helper](../../priv/static/site/siwa-site.mjs)
and the [website guide](../../priv/static/websites.md).

## Why this SDK exists

The zero-dependency starter helper (`siwa-site.mjs`) forwards every request to `POST /api/shared/siwa/http-verify` so there is never an unverified cache bypass.

When your site serves high-volume authenticated reads (`GET` / `HEAD`), `@regents-ai/siwa-verify` can check eligible reads locally for up to 60 seconds.

1. The first read goes to `POST /api/shared/siwa/http-verify` with `"lease": true`.
2. `siwa-server` verifies the request, applies billing/policies, and returns a verifier-signed `siwa-read-lease+jws` (`leaseToken`) valid for up to **60 seconds**, containing the agent's verified identity, `effectivePolicy`, `pqKeyId`, `pqPublicKey` (raw 1,952-byte FIPS 204 ML-DSA-65 public key), and `policyVersion`.
3. For subsequent reads during that 60s window, `checkAgent(req, { readOnly: true })` **cryptographically verifies every fresh request locally**:
   - RFC 9421 signing base, covered components, timestamp/expiry window, and local replay protection
   - Classical `secp256k1` EIP-191 signature (`sig1`, for `ecc_only` and `hybrid_both`)
   - Native FIPS 204 `ML-DSA-65` signature (`sig2`, for `hybrid_both` and `pq_only`)
   - Monotonic policy enforcement (refuses PQ downgrades)
   - With `startPolicySync()`, the verifier fetches `GET /api/shared/siwa/lease-state` at startup and every 30 seconds by default. Policy and denylist changes take effect on sync.
4. Writes (`POST`, `PUT`, `PATCH`, `DELETE`) and smart-wallet (`erc1271` / `erc6492`) signatures always go straight to `http-verify`.
5. On a Node that cannot check `ML-DSA-65` itself (Node 22, for one), reads from `hybrid_both` and `pq_only` agents also go straight to `http-verify`; `ecc_only` reads are still checked locally.

## Usage

Use Node 20 or newer. From your application directory, install the package from a local
checkout of `regents-ai/siwa-server`. Replace the example path with your checkout path.

```sh
npm install --install-links "/path/to/siwa-server/sdk/siwa-verify"
```

Then import the installed package in your server.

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
