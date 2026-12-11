// SIWA by Regents: types for siwa-site.mjs, a site's check, for a TypeScript server.
//
// Keep this file beside siwa-site.mjs and import `checkAgent` from it as usual.
// Guide: https://siwa.regents.sh/websites.md

/** A cryptographically verified Hello Card asserting the agent is paired on a Regent site. */
export interface HelloCard {
  cardId: string;
  subject: string;
  name: string;
  person: string;
  pairedAt: string;
  pairedOn: string;
  issuedAt: string;
  expiresAt: string;
  alg?: "EdDSA" | "ML-DSA-65";
}

/** SIWA's answer about the agent that signed a request. Other fields describe the signature. */
export interface Agent {
  /** The caller ID: `eip155:<chain id>:<address>`, in lowercase. Store this. */
  subject: string;
  /** The agent's address, in lowercase. */
  walletAddress: `0x${string}`;
  /** The chain the agent signed in on: `8453` for Base, `1` for Ethereum. */
  chainId: 1 | 8453;
  /** `eoa_recovery` for an ordinary key; `erc1271` or `erc6492` for a smart wallet; `mldsa65` for PQ-only. */
  verificationMethod: "eoa_recovery" | "erc1271" | "erc6492" | "mldsa65";
  /** Monotonic signature policy enforced for this agent (`ecc_only`, `hybrid_both`, or `pq_only`). */
  effectivePolicy?: "ecc_only" | "hybrid_both" | "pq_only";
  /** Enrolled FIPS 204 ML-DSA-65 key identifier when verified under SIWA v3. */
  pqKeyId?: string;
  /** Base64url-encoded raw 1,952-byte FIPS 204 ML-DSA-65 public key when enrolled. */
  pqPublicKey?: string;
  /** Deterministic SHA-256 policy + denylist version hash for the site when leased. */
  policyVersion?: string;
  /** ISO-8601 expiry when a read-only lease was issued (60s default). */
  leaseExpiresAt?: string;
  /** Compact Ed25519 JWS (`siwa-read-lease+jws`) verifiable against `/.well-known/jwks.json`. */
  leaseToken?: string;
  /** Optional compact ML-DSA-65 JWS read-lease token. */
  leaseTokenPq?: string;
  /** The agent's listing in the public ERC-8004 agent registry on Base, or `null`. */
  agentRegistration: {
    /** The registry and the agent's number in it. */
    agentId: string;
    /** The agent's number in the registry, alone. */
    tokenId: string;
    /** A page you can link to. */
    registryUrl: string;
    /** The listing's own profile, or `null`. */
    profileUrl: string | null;
  } | null;
  /** The person who vouched for the agent with World ID, or `null`. */
  agentBook: {
    /** That person's anonymous number. */
    humanId: string;
    /** How many agents have accepted the same person. */
    agentCount: number;
  } | null;
  /** Cryptographically verified Hello Card when `x-siwa-hello-card` was sent, or `null`. */
  helloCard?: HelloCard | null;
  /** Production sites only. */
  usage?: {
    /** Always `true`: an agent you checked is active this period. */
    activeThisPeriod: true;
    /** `true` on the agent's first check this billing period, the one that counts toward your bill, and `false` every time after. */
    newThisPeriod: boolean;
  };
}

/** A refusal, ready to send back to the agent as it is. */
export interface Refusal {
  /** `401` when the agent's signature is at fault; `403` when blocked or missing a site policy; `503` for site/SIWA trouble. */
  status: 401 | 403 | 503;
  /** `signature_required`, `agent_blocked`, `site_policy_*`, SIWA's own code, or `service_unavailable`. */
  code: string;
  /** A sentence for the agent. */
  message: string;
  /** Optional guidance from SIWA on how the agent should recover. */
  hint?: string;
  /** SIWA's `retry-after` to pass on, or `null`. */
  retryAfter: string | null;
}

/** Clears cached JWKS keys (kept as `clearLeaseCache` for backwards compatibility). */
export function clearLeaseCache(): void;

/** Verifies a compact `siwa-hello-card+jws` Ed25519 Hello Card against `/.well-known/jwks.json`. */
export function verifyHelloCard(
  cardToken: string,
  expectedSubject?: string | null,
  options?: { jwksUrl?: string; timeoutMs?: number },
): Promise<HelloCard | null>;

/**
 * Asks SIWA whether an agent signed this exact request for your site.
 *
 * Resolves to `{ agent }`, SIWA's answer about the agent, or to `{ refusal }`.
 * Note: `readOnly` is ignored by the zero-dependency helper so every request receives full
 * cryptographic verification through `http-verify`. Use `@regents-ai/siwa-verify` for
 * cryptographically verified 60s local read-lease caching (`secp256k1` + `ML-DSA-65`).
 */
export function checkAgent(
  request: Request,
  options?: {
    key?: string | undefined;
    host?: string | undefined;
    /** @deprecated Ignored in zero-dep helper; use `@regents-ai/siwa-verify` for verified local read leases. */
    readOnly?: boolean | undefined;
    timeoutMs?: number | undefined;
  },
): Promise<{ agent: Agent; refusal?: undefined } | { agent?: undefined; refusal: Refusal }>;
