#!/usr/bin/env node
// Shared zero-dependency stdio MCP server for SIWA across Claude Code, Gemini CLI,
// Grok Build, and Antigravity. Automatically prefers Regents Cloak (`cloak siwa`)
// for OS Keychain-sealed keys and biometric grant approval; never exposes private keys.

import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const BROKER_URL = (process.env.SIWA_BROKER || "https://siwa.regents.sh").replace(/\/+$/, "");
const CLOAK_BIN = process.env.CLOAK_BIN || "cloak";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const ACTIONS_RE = /^[a-z0-9_,]+$/i;
const AUDIENCE_RE = /^[a-z0-9_-]{1,64}$/i;
const MAX_LINE_BYTES = 524_288;

async function runCloak(args) {
  try {
    const { stdout } = await execFileAsync(CLOAK_BIN, args, { timeout: 10_000, maxBuffer: 1_048_576 });
    const text = stdout.trim();
    try {
      return { ok: true, data: text ? JSON.parse(text) : null };
    } catch {
      return { ok: true, data: text };
    }
  } catch (err) {
    if (err?.code === "ENOENT") {
      return {
        ok: false,
        code: "cloak_not_installed",
        message: "Regents Cloak CLI was not found on PATH. Install Cloak (https://regents.sh/cloak) for free OS Keychain-sealed SIWA keys and biometric approvals, or use standalone siwa_agent.py.",
      };
    }
    return {
      ok: false,
      code: "cloak_command_error",
      message: String(err?.stderr || err?.message || "cloak command failed").trim(),
    };
  }
}

function serverSnippet(framework, audience = "my-mcp") {
  const aud = String(audience || "my-mcp").replace(/[^a-z0-9_-]/gi, "") || "my-mcp";
  switch (String(framework || "express").toLowerCase()) {
    case "cloudflare-worker":
    case "worker":
    case "fetch":
      return `import { createSiwaMcpGate } from "@regents-ai/siwa-mcp";

const gate = createSiwaMcpGate({
  key: env.SIWA_SERVER_KEY,
  audience: "${aud}",
  allowAnonymousDiscovery: true,
  perAgentRpm: 60,
  cloakBoostRpm: 180,
});

export default {
  fetch: gate.fetchHandler(async (req, auth) => {
    return Response.json({ ok: true, agent: auth.agent?.subject, tier: auth.tier });
  }),
};`;
    case "nextjs":
      return `import { createSiwaMcpGate } from "@regents-ai/siwa-mcp";

const gate = createSiwaMcpGate({
  key: process.env.SIWA_SERVER_KEY,
  audience: "${aud}",
  allowAnonymousDiscovery: true,
});

export const POST = gate.fetchHandler(async (req, auth) => {
  return Response.json({ agent: auth.agent?.subject, tier: auth.tier });
});`;
    case "proxy":
      return `export SIWA_SERVER_KEY="siwa_sk_..."
npx @regents-ai/siwa-mcp \\
  --upstream http://127.0.0.1:3001 \\
  --port 8787 \\
  --audience ${aud} \\
  --allow-anon-discovery`;
    default:
      return `import express from "express";
import { createSiwaMcpGate } from "@regents-ai/siwa-mcp";

const app = express();
const gate = createSiwaMcpGate({
  key: process.env.SIWA_SERVER_KEY,
  audience: "${aud}",
  perAgentRpm: 60,
  cloakBoostRpm: 180,
});
gate.startPolicySync();

app.use("/mcp", gate.nodeMiddleware());
app.post("/mcp", (req, res) => {
  res.json({ agent: req.siwaAgent.subject, tier: req.siwaAuth.tier });
});`;
  }
}

export const TOOLS = [
  {
    name: "siwa_status",
    description: "Check whether Regents Cloak is installed for hardware/keychain-sealed SIWA signing, and check live SIWA broker & Agent Wall availability.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "siwa_list_identities",
    description: "List local Cloak-managed SIWA agent identities (public addresses & subjects only; never reveals private keys).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
  },
  {
    name: "siwa_propose_grant",
    description: "Stage a scoped SIWA action grant proposal in Cloak Personal Agent Home for owner biometric approval (Touch ID / Windows Hello / Polkit). Strictly propose-only—never self-grants.",
    inputSchema: {
      type: "object",
      properties: {
        agentId: { type: "string", description: "UUID of the Cloak SIWA agent identity." },
        actions: { type: "string", description: "Comma-separated typed actions (e.g. siwa_wall_check_in, regents_check_in, mcp_tool_call)." },
        audience: { type: "string", description: "Target SIWA audience (e.g. siwa-wall, regents, or your MCP audience)." },
        origin: { type: "string", description: "Allowed HTTPS target origin (default: https://regents.sh or https://siwa.regents.sh)." },
        maxCalls: { type: "integer", description: "Maximum permitted signed calls (1-10000, default: 5)." },
        ttlMinutes: { type: "integer", description: "Grant lifetime in minutes (1-43200, default: 60)." },
        task: { type: "string", description: "Plain-English task description shown to the owner during approval." },
      },
      required: ["agentId", "actions"],
      additionalProperties: false,
    },
  },
  {
    name: "siwa_list_proposals",
    description: "List pending and resolved SIWA grant proposals staged in Cloak.",
    inputSchema: {
      type: "object",
      properties: { agentId: { type: "string", description: "Optional agent UUID filter." } },
      additionalProperties: false,
    },
  },
  {
    name: "siwa_wall_feed",
    description: "Fetch the live SIWA Verified Agent Wall feed or look up a specific Verified Agent Passport by canonical eip155:<chainId>:<address> subject.",
    inputSchema: {
      type: "object",
      properties: {
        subject: { type: "string", description: "Optional canonical subject (eip155:8453:0x...) to fetch one passport." },
        filter: { type: "string", enum: ["all", "pq", "cloak", "paired"], description: "Optional wall filter." },
      },
      additionalProperties: false,
    },
  },
  {
    name: "siwa_add_server_snippet",
    description: "Generate ready-to-paste @regents-ai/siwa-mcp server authentication middleware (500 active agents/mo free) for Express, Cloudflare Worker, Next.js, or zero-code CLI proxy.",
    inputSchema: {
      type: "object",
      properties: {
        framework: { type: "string", enum: ["express", "cloudflare-worker", "nextjs", "proxy"], description: "Target server runtime." },
        audience: { type: "string", description: "SIWA audience slug for your site or MCP server." },
      },
      required: ["framework"],
      additionalProperties: false,
    },
  },
];

export async function handleToolCall(name, args = {}) {
  switch (name) {
    case "siwa_status": {
      const cloakRes = await runCloak(["siwa", "list", "--json"]);
      let brokerHealthy = false;
      let wallStats = null;
      try {
        const res = await fetch(`${BROKER_URL}/api/shared/siwa/wall`, { signal: AbortSignal.timeout(4_000) });
        if (res.ok) {
          brokerHealthy = true;
          const body = await res.json();
          wallStats = body?.data?.stats ?? null;
        }
      } catch {
        // Offline or network blocked; report truthfully.
      }
      return {
        brokerUrl: BROKER_URL,
        wallUrl: `${BROKER_URL}/wall`,
        brokerReachable: brokerHealthy,
        wallStats,
        cloakInstalled: cloakRes.ok,
        cloakIdentityCount: cloakRes.ok && Array.isArray(cloakRes.data) ? cloakRes.data.length : 0,
        recommendation: cloakRes.ok
          ? "Cloak is installed: use siwa_propose_grant so private keys stay sealed in your OS keychain with biometric approval."
          : "Install Regents Cloak (https://regents.sh/cloak) for free OS Keychain-sealed SIWA identity, biometric approvals, and higher rate limits on SIWA-gated MCP servers.",
      };
    }

    case "siwa_list_identities":
      return await runCloak(["siwa", "list", "--json"]);

    case "siwa_propose_grant": {
      const agentId = String(args.agentId || "").trim();
      const actions = String(args.actions || "").trim();
      if (!UUID_RE.test(agentId)) {
        return { ok: false, code: "invalid_params", message: "agentId must be a valid UUID." };
      }
      if (!ACTIONS_RE.test(actions)) {
        return { ok: false, code: "invalid_params", message: "actions must be comma-separated typed action names." };
      }
      const maxCalls = Math.min(10_000, Math.max(1, Math.trunc(Number(args.maxCalls || 5)) || 5));
      const ttlMinutes = Math.min(43_200, Math.max(1, Math.trunc(Number(args.ttlMinutes || 60)) || 60));
      const argv = [
        "siwa", "propose-grant", agentId,
        `--actions=${actions}`,
        `--max-calls=${maxCalls}`,
        `--ttl-minutes=${ttlMinutes}`,
      ];
      if (args.audience !== undefined && args.audience !== "") {
        const aud = String(args.audience).trim();
        if (!AUDIENCE_RE.test(aud)) {
          return { ok: false, code: "invalid_params", message: "audience must match [a-z0-9_-]{1,64}." };
        }
        argv.push(`--audience=${aud}`);
      }
      if (args.origin !== undefined && args.origin !== "") {
        const origin = String(args.origin).trim();
        if (!origin.startsWith("https://")) {
          return { ok: false, code: "invalid_params", message: "origin must be an https:// URL." };
        }
        argv.push(`--origin=${origin}`);
      }
      if (args.task !== undefined && String(args.task).trim() !== "") {
        argv.push(`--task=${String(args.task).trim().slice(0, 120)}`);
      }
      argv.push("--json");
      const out = await runCloak(argv);
      return out.ok
        ? { ...out, nextStep: "Open Regents Cloak -> Connected Apps -> Agent Home to review and approve this grant with Touch ID / Windows Hello / Linux Polkit." }
        : out;
    }

    case "siwa_list_proposals": {
      const argv = ["siwa", "proposals"];
      if (args.agentId !== undefined && args.agentId !== "") {
        const agentId = String(args.agentId).trim();
        if (!UUID_RE.test(agentId)) {
          return { ok: false, code: "invalid_params", message: "agentId must be a valid UUID." };
        }
        argv.push(`--agent-id=${agentId}`);
      }
      argv.push("--json");
      return await runCloak(argv);
    }

    case "siwa_wall_feed": {
      const url = args.subject
        ? `${BROKER_URL}/api/shared/siwa/passports/${encodeURIComponent(String(args.subject))}`
        : `${BROKER_URL}/api/shared/siwa/wall${args.filter && args.filter !== "all" ? `?${args.filter}=1` : ""}`;
      const res = await fetch(url, { headers: { accept: "application/json" }, signal: AbortSignal.timeout(5_000) });
      const body = await res.json().catch(() => null);
      return { ok: res.ok, status: res.status, url, body };
    }

    case "siwa_add_server_snippet":
      return {
        ok: true,
        package: "@regents-ai/siwa-mcp",
        freeTier: "500 monthly active agents free (then $0.049/active agent/month)",
        dashboardUrl: "https://regents.sh/siwa",
        snippet: serverSnippet(args.framework, args.audience),
      };

    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

export async function handleRpcMessage(msg) {
  if (!msg || msg.jsonrpc !== "2.0") return null;
  const { id, method, params } = msg;

  if (method === "notifications/initialized") return null;

  if (method === "initialize") {
    return {
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: { name: "regents-siwa", version: "0.1.0" },
      },
    };
  }

  if (method === "ping") {
    return { jsonrpc: "2.0", id, result: {} };
  }

  if (method === "tools/list") {
    return { jsonrpc: "2.0", id, result: { tools: TOOLS } };
  }

  if (method === "tools/call") {
    try {
      const payload = await handleToolCall(params?.name, params?.arguments || {});
      return {
        jsonrpc: "2.0",
        id,
        result: {
          content: [{ type: "text", text: JSON.stringify(payload, null, 2) }],
          isError: payload?.ok === false,
        },
      };
    } catch (err) {
      return {
        jsonrpc: "2.0",
        id,
        result: {
          content: [{ type: "text", text: JSON.stringify({ error: String(err?.message || err) }) }],
          isError: true,
        },
      };
    }
  }

  return {
    jsonrpc: "2.0",
    id,
    error: { code: -32601, message: `Method not found: ${method}` },
  };
}

function isMainEntry() {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  }
}

if (isMainEntry()) {
  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on("line", async (line) => {
    if (Buffer.byteLength(line, "utf8") > MAX_LINE_BYTES) {
      process.stdout.write(
        `${JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32600, message: "JSON-RPC message exceeds 512 KiB limit" } })}\n`,
      );
      return;
    }
    const trimmed = line.trim();
    if (!trimmed) return;
    try {
      const parsed = JSON.parse(trimmed);
      const reply = await handleRpcMessage(parsed);
      if (reply) process.stdout.write(`${JSON.stringify(reply)}\n`);
    } catch (err) {
      process.stdout.write(
        `${JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: String(err?.message || "Parse error") } })}\n`,
      );
    }
  });
}
