#!/usr/bin/env node
// Standalone zero-code SIWA authentication reverse proxy for any remote or local MCP server.

import { createSiwaMcpGate } from "../src/index.mjs";

function parseArgs(argv) {
  const opts = {
    upstream: process.env.SIWA_MCP_UPSTREAM || "",
    port: Number(process.env.PORT || 8787),
    host: process.env.HOST || "127.0.0.1",
    publicHost: process.env.SIWA_PUBLIC_HOST || "",
    audience: process.env.SIWA_AUDIENCE || "",
    serviceUrl: process.env.SIWA_URL || "https://siwa.regents.sh",
    key: process.env.SIWA_SERVER_KEY || "",
    rpm: Number(process.env.SIWA_PER_AGENT_RPM || 60),
    cloakRpm: Number(process.env.SIWA_CLOAK_BOOST_RPM || 180),
    allowAnonymousDiscovery: process.env.SIWA_ALLOW_ANON_DISCOVERY === "true",
    requirePq: process.env.SIWA_REQUIRE_PQ === "true",
    requireHelloCard: process.env.SIWA_REQUIRE_HELLO_CARD === "true",
    requireHuman: process.env.SIWA_REQUIRE_HUMAN === "true",
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      opts.help = true;
    } else if (arg === "--upstream") {
      opts.upstream = argv[++i] || "";
    } else if (arg === "--port") {
      opts.port = Number(argv[++i]);
    } else if (arg === "--host") {
      opts.host = argv[++i] || "127.0.0.1";
    } else if (arg === "--public-host") {
      opts.publicHost = argv[++i] || "";
    } else if (arg === "--audience") {
      opts.audience = argv[++i] || "";
    } else if (arg === "--service-url") {
      opts.serviceUrl = argv[++i] || opts.serviceUrl;
    } else if (arg === "--rpm") {
      opts.rpm = Number(argv[++i]);
    } else if (arg === "--cloak-rpm") {
      opts.cloakRpm = Number(argv[++i]);
    } else if (arg === "--allow-anon-discovery") {
      opts.allowAnonymousDiscovery = true;
    } else if (arg === "--require-pq") {
      opts.requirePq = true;
    } else if (arg === "--require-hello-card") {
      opts.requireHelloCard = true;
    } else if (arg === "--require-human") {
      opts.requireHuman = true;
    }
  }
  return opts;
}

const opts = parseArgs(process.argv.slice(2));
if (opts.help || !opts.upstream) {
  console.error(`Usage: siwa-mcp-proxy --upstream <url> [options]

Put SIWA authentication, per-agent rate limits, and viral 401 agent onboarding in front
of any remote MCP server or HTTP API—500 monthly active agents free.

Options:
  --upstream <url>         Upstream MCP/HTTP server URL (or SIWA_MCP_UPSTREAM)
  --port <n>               Listen port (default: 8787)
  --host <addr>            Bind address (default: 127.0.0.1)
  --public-host <host>     Public authority expected in RFC 9421 signatures
  --audience <name>        Site audience shown in WWW-Authenticate challenges
  --service-url <url>      SIWA broker URL (default: https://siwa.regents.sh)
  --rpm <n>                Standard per-agent requests/min (default: 60)
  --cloak-rpm <n>          Trusted tier (Cloak / PQ / Owner-Paired) requests/min (default: 180)
  --allow-anon-discovery   Allow unauthenticated MCP initialize & tools/list
  --require-pq             Require FIPS 204 ML-DSA-65 post-quantum signature
  --require-hello-card     Require verified owner-paired Hello Card
  --require-human          Require verified World AgentBook human backing

Environment:
  SIWA_SERVER_KEY          Site server key (siwa_sk_...) from https://regents.sh/siwa
`);
  process.exit(opts.help ? 0 : 2);
}

const gate = createSiwaMcpGate({
  key: opts.key,
  serviceUrl: opts.serviceUrl,
  audience: opts.audience,
  perAgentRpm: opts.rpm,
  cloakBoostRpm: opts.cloakRpm,
  allowAnonymousDiscovery: opts.allowAnonymousDiscovery,
  requirePq: opts.requirePq,
  requireHelloCard: opts.requireHelloCard,
  requireHuman: opts.requireHuman,
});

gate.startPolicySync();
const { address } = await gate.startProxyServer({
  upstream: opts.upstream,
  port: opts.port,
  host: opts.host,
  publicHost: opts.publicHost || undefined,
});

console.error(
  `[siwa-mcp-proxy] listening on http://${address.address}:${address.port} -> ${opts.upstream} (rpm=${opts.rpm}, trusted-rpm=${opts.cloakRpm})`,
);
