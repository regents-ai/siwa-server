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

export interface VerifiedAgent {
  verified: true;
  subject: string;
  walletAddress: `0x${string}`;
  chainId: number;
  keyId?: string;
  verificationMethod: "eoa_recovery" | "erc1271" | "erc6492" | "mldsa65";
  effectivePolicy: "ecc_only" | "hybrid_both" | "pq_only";
  pqKeyId?: string;
  pqPublicKey?: string;
  policyVersion?: string;
  leaseExpiresAt?: string;
  leaseToken?: string;
  leaseTokenPq?: string;
  verifiedLocally: boolean;
  agentRegistration: {
    agentId: string;
    tokenId: string;
    registryUrl: string;
    profileUrl: string | null;
  } | null;
  agentBook: {
    humanId: string;
    agentCount: number;
  } | null;
  helloCard?: HelloCard | null;
  usage?: {
    activeThisPeriod: true;
    newThisPeriod: boolean;
  };
}

export interface VerificationRefusal {
  status: 400 | 401 | 403 | 409 | 503;
  code: string;
  message: string;
  hint?: string;
  retryAfter: string | null;
}

export interface SiteLeaseState {
  siteId: string;
  audience: string;
  policyVersion: string;
  policies: {
    requirePqHybrid?: boolean;
    requireAgentBook?: boolean;
    requireErc8004?: boolean;
  };
  blockedSubjects: Set<string>;
  blockedHumans: Set<string>;
  leaseSeconds: number;
  syncedAtMs: number;
}

export interface SiwaVerifierConfig {
  key?: string;
  serviceUrl?: string;
  timeoutMs?: number;
  leaseTtlMs?: number;
  syncPolicyMs?: number;
  signatureToleranceSeconds?: number;
  fetch?: typeof globalThis.fetch;
  now?: () => number;
  verifyMldsa65?: (message: string | Uint8Array, signature: Uint8Array, publicKey: Uint8Array) => boolean;
}

export interface CheckAgentOptions {
  readOnly?: boolean;
  host?: string;
  timeoutMs?: number;
}

export interface SiwaVerifier {
  checkAgent(
    request: Request,
    options?: CheckAgentOptions,
  ): Promise<
    { agent: VerifiedAgent; refusal?: undefined } | { agent?: undefined; refusal: VerificationRefusal }
  >;
  syncLeaseState(): Promise<SiteLeaseState | null>;
  startPolicySync(): void;
  stopPolicySync(): void;
  verifyHelloCard(cardToken: string, expectedSubject?: string | null): Promise<HelloCard | null>;
  clearCache(): void;
}

export function createSiwaVerifier(config?: SiwaVerifierConfig): SiwaVerifier;
