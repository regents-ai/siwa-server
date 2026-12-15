export interface SiwaMcpGateConfig {
  key?: string;
  serviceUrl?: string;
  audience?: string;
  perAgentRpm?: number;
  cloakBoostRpm?: number;
  windowMs?: number;
  maxBodyBytes?: number;
  upstreamTimeoutMs?: number;
  trustCloakHeader?: boolean;
  requireHelloCard?: boolean;
  requireHuman?: boolean;
  requirePq?: boolean;
  allowAnonymousDiscovery?: boolean;
  discoveryMethods?: Iterable<string>;
  timeoutMs?: number;
  leaseTtlMs?: number;
  syncPolicyMs?: number;
  fetch?: typeof globalThis.fetch;
  now?: () => number;
  verifier?: unknown;
}

export interface SiwaTrustSignals {
  authMode: string;
  pqEnrolled: boolean;
  ownerPaired: boolean;
  pairedOn: string | null;
  humanId: string | null;
  erc8004AgentId: string | null;
  cloakHint: boolean;
}

export interface SiwaRateLimitInfo {
  allowed: boolean;
  limit: number;
  remaining: number;
  retryAfter: number | null;
}

export interface SiwaGateOk {
  ok: true;
  anonymousDiscovery: boolean;
  agent: Record<string, unknown> | null;
  tier: "trusted" | "standard" | "anonymous";
  signals: SiwaTrustSignals | null;
  rateLimit: SiwaRateLimitInfo | null;
  headers: Record<string, string>;
}

export interface SiwaGateDenied {
  ok: false;
  status: number;
  headers: Record<string, string>;
  body: Record<string, unknown>;
}

export type SiwaGateResult = SiwaGateOk | SiwaGateDenied;

export function stripVerifiedHeaders(headers: Headers | Record<string, string | string[] | undefined>): Headers;
export function verifiedHeadersFor(result: SiwaGateOk): Record<string, string>;

export function createSiwaMcpGate(config?: SiwaMcpGateConfig): {
  verifyRequest(request: Request, options?: { host?: string; readOnly?: boolean; timeoutMs?: number }): Promise<SiwaGateResult>;
  fetchHandler(
    handler: (request: Request, auth: SiwaGateOk, env?: unknown, ctx?: unknown) => Promise<Response> | Response,
    options?: { host?: string; readOnly?: boolean; timeoutMs?: number },
  ): (request: Request, env?: unknown, ctx?: unknown) => Promise<Response>;
  nodeMiddleware(options?: { host?: string; readOnly?: boolean; timeoutMs?: number }): (req: any, res: any, next: (err?: unknown) => void) => Promise<void>;
  startProxyServer(options: { upstream: string; port?: number; host?: string; publicHost?: string }): Promise<{ server: any; address: any }>;
  startPolicySync(): void;
  stopPolicySync(): void;
  verifier: unknown;
};
