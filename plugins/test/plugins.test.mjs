import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { TOOLS, handleRpcMessage } from "../siwa-mcp-client/server.mjs";

const PLUGINS_ROOT = path.resolve(import.meta.dirname, "..");

function readJson(rel) {
  return JSON.parse(fs.readFileSync(path.join(PLUGINS_ROOT, rel), "utf8"));
}

function walkFiles(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkFiles(full));
    else out.push(full);
  }
  return out;
}

test("all 4 harness plugin manifests parse cleanly and follow platform rules", () => {
  const claudePlugin = readJson("claude-code/.claude-plugin/plugin.json");
  const claudeMarket = readJson("claude-code/.claude-plugin/marketplace.json");
  const claudeMcp = readJson("claude-code/.mcp.json");
  assert.equal(claudePlugin.name, "regents-siwa");
  assert.equal(claudeMarket.plugins[0].name, "regents-siwa");
  assert.ok(claudeMcp.mcpServers.siwa.command === "node");

  const geminiExt = readJson("gemini-cli/gemini-extension.json");
  assert.equal(geminiExt.name, "regents-siwa");
  assert.equal(geminiExt.contextFileName, "GEMINI.md");
  assert.ok(fs.existsSync(path.join(PLUGINS_ROOT, "gemini-cli/GEMINI.md")));

  const grokPlugin = readJson("grok-build/plugin.json");
  const grokMcp = readJson("grok-build/mcp.json");
  assert.equal(grokPlugin.name, "regents-siwa");
  assert.ok(grokMcp.mcpServers.siwa.command === "node");

  const agyPlugin = readJson("antigravity/plugin.json");
  const agyMcp = readJson("antigravity/mcp_config.json");
  assert.match(agyPlugin.name, /^[a-z0-9-]+$/);
  assert.equal(agyPlugin.suggestedPrompts.length, 3);
  assert.match(agyPlugin.logo, /\.svg$/);
  assert.ok(fs.existsSync(path.join(PLUGINS_ROOT, "antigravity", agyPlugin.logo)));
  assert.ok(agyMcp.mcpServers["regents-siwa"].command === "node");
  const agyRules = fs.readFileSync(path.join(PLUGINS_ROOT, "antigravity/rules/AGENTS.md"), "utf8");
  assert.ok(!agyRules.startsWith("---"), "Antigravity rules/AGENTS.md must not have YAML frontmatter");
});

test("public plugin files never contain banned internal security jargon", () => {
  const banned = /\bfail[- ]closed\b/i;
  for (const file of walkFiles(PLUGINS_ROOT)) {
    if (file.endsWith("plugins.test.mjs")) continue;
    const text = fs.readFileSync(file, "utf8");
    assert.doesNotMatch(text, banned, `banned copy in ${path.relative(PLUGINS_ROOT, file)}`);
  }
});

test("shared siwa-mcp-client handles JSON-RPC initialize, tools/list, and tools/call cleanly", async () => {
  const init = await handleRpcMessage({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} });
  assert.equal(init.result.serverInfo.name, "regents-siwa");

  const list = await handleRpcMessage({ jsonrpc: "2.0", id: 2, method: "tools/list" });
  assert.equal(list.result.tools.length, TOOLS.length);
  const names = list.result.tools.map((t) => t.name);
  assert.ok(names.includes("siwa_propose_grant"));
  assert.ok(names.includes("siwa_add_server_snippet"));

  const snip = await handleRpcMessage({
    jsonrpc: "2.0",
    id: 3,
    method: "tools/call",
    params: { name: "siwa_add_server_snippet", arguments: { framework: "cloudflare-worker", audience: "demo-mcp" } },
  });
  assert.equal(snip.result.isError, false);
  const parsed = JSON.parse(snip.result.content[0].text);
  assert.equal(parsed.ok, true);
  assert.match(parsed.snippet, /createSiwaMcpGate/);
  assert.match(parsed.snippet, /demo-mcp/);

  // Flag injection attempts in siwa_propose_grant are rejected before invoking cloak CLI
  const injected = await handleRpcMessage({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: { name: "siwa_propose_grant", arguments: { agentId: "--version", actions: "regents_check_in" } },
  });
  assert.equal(injected.result.isError, true);
  assert.equal(JSON.parse(injected.result.content[0].text).code, "invalid_params");
});
