// RFC 9421 signature-input / signature parsing and canonical SIWA v2 + v3 signing-base builder.
// Matches `Siwa.Contract`, `Siwa.RequestAuth`, `Siwa.ContractV3`, and `Siwa.HybridRequestAuth`.

import crypto from "node:crypto";

export const V2_BASE_COMPONENTS = Object.freeze([
  "@method",
  "@path",
  "@authority",
  "x-siwa-receipt",
  "x-key-id",
  "x-timestamp",
  "x-agent-wallet-address",
  "x-agent-chain-id",
]);

export const V3_BASE_COMPONENTS = Object.freeze([
  ...V2_BASE_COMPONENTS,
  "x-siwa-pq-key-id",
]);

export const BODY_COMPONENT = "content-digest";
export const MAX_COMBINED_HEADER_BYTES = 16_384;
export const DEFAULT_TOLERANCE_SECONDS = 300;
export const EMPTY_BODY_DIGEST = `sha-256=:${crypto.createHash("sha256").update("").digest("base64")}:`;

export const FORWARDED_HEADERS = Object.freeze([
  "x-siwa-signature",
  "x-siwa-signature-input",
  "x-siwa-receipt",
  "x-key-id",
  "x-timestamp",
  "x-agent-wallet-address",
  "x-agent-chain-id",
  "x-siwa-pq-key-id",
  "x-siwa-hello-card",
  "content-digest",
]);

const POSITIVE_INT_RE = /^[1-9][0-9]*$/;
const SINGLE_INPUT_RE = /^(sig[12])=(\(([^)]+)\)((?:;.+)*))$/;
const SINGLE_SIG_RE = /^(sig[12])=:([A-Za-z0-9+/=]+):$/;

export function lowercaseHeaders(headers) {
  const out = {};
  if (!headers) return out;
  if (typeof headers.forEach === "function" && typeof headers.get === "function") {
    headers.forEach((value, key) => {
      out[String(key).toLowerCase()] = String(value).trim();
    });
    return out;
  }
  for (const [key, value] of Object.entries(headers)) {
    if (value !== undefined && value !== null) {
      out[String(key).toLowerCase()] = String(value).trim();
    }
  }
  return out;
}

export function normalizeAuthority(host) {
  if (!host || typeof host !== "string") return "";
  return host.trim().toLowerCase();
}

export function sha256ContentDigest(bytes) {
  if (!bytes || bytes.byteLength === 0) return null;
  const buf = bytes instanceof Uint8Array ? bytes : Buffer.from(bytes);
  return `sha-256=:${crypto.createHash("sha256").update(buf).digest("base64")}:`;
}

export function parsePositiveInt(value) {
  if (typeof value === "number" && Number.isInteger(value) && value > 0) return value;
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!POSITIVE_INT_RE.test(trimmed)) return null;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

function parseComponents(blob) {
  const tokens = blob.trim().split(/\s+/).filter(Boolean);
  if (tokens.length === 0) return null;
  const components = [];
  const seen = new Set();
  for (const token of tokens) {
    if (!token.startsWith('"') || !token.endsWith('"') || token.length < 3) return null;
    const name = token.slice(1, -1);
    if (seen.has(name)) return null;
    seen.add(name);
    components.push(name);
  }
  return components;
}

function parseParams(blob) {
  const parts = blob.split(";").filter(Boolean);
  const map = new Map();
  for (const part of parts) {
    const eq = part.indexOf("=");
    if (eq <= 0) return null;
    const k = part.slice(0, eq);
    let v = part.slice(eq + 1);
    if (map.has(k)) return null;
    if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
      v = v.slice(1, -1);
    }
    map.set(k, v);
  }

  const created = parsePositiveInt(map.get("created"));
  const expires = parsePositiveInt(map.get("expires"));
  const nonce = map.get("nonce");
  const keyid = map.get("keyid");
  const alg = map.get("alg") ?? null;

  if (!created || !expires || expires <= created) return null;
  if (!nonce || !keyid) return null;

  return { created, expires, nonce, keyid, alg };
}

export function parseSignatureInputs(header) {
  if (typeof header !== "string" || !header.trim()) return null;
  const items = header.split(",").map((s) => s.trim()).filter(Boolean);
  if (items.length === 0) return null;
  const result = {};
  for (const item of items) {
    const m = SINGLE_INPUT_RE.exec(item);
    if (!m) return null;
    const [, label, rawParams, compsBlob, paramsBlob] = m;
    if (result[label]) return null;
    const components = parseComponents(compsBlob);
    const params = parseParams(paramsBlob);
    if (!components || !params) return null;
    result[label] = {
      label,
      components,
      created: params.created,
      expires: params.expires,
      nonce: params.nonce,
      keyid: params.keyid,
      alg: params.alg,
      rawParams,
    };
  }
  return result;
}

export function parseSignatures(header) {
  if (typeof header !== "string" || !header.trim()) return null;
  const items = header.split(",").map((s) => s.trim()).filter(Boolean);
  if (items.length === 0) return null;
  const result = {};
  for (const item of items) {
    const m = SINGLE_SIG_RE.exec(item);
    if (!m) return null;
    const [, label, b64] = m;
    if (result[label]) return null;
    const bytes = Buffer.from(b64, "base64");
    if (bytes.length === 0) return null;
    result[label] = new Uint8Array(bytes);
  }
  return result;
}

export function canonicalV2Params(parsed) {
  const comps = parsed.components.map((c) => `"${c}"`).join(" ");
  return `(${comps});created=${parsed.created};expires=${parsed.expires};nonce="${parsed.nonce}";keyid="${parsed.keyid}"`;
}

export function buildSigningBase({ method, path, authority, headers }, components, signatureParams) {
  const lines = [];
  for (const component of components) {
    let value;
    if (component === "@method") {
      value = String(method).toLowerCase();
    } else if (component === "@path") {
      value = String(path);
    } else if (component === "@authority") {
      value = String(authority);
    } else {
      value = headers[component];
      if (value === undefined) return null;
    }
    lines.push(`"${component}": ${value}`);
  }
  lines.push(`"@signature-params": ${signatureParams}`);
  return lines.join("\n");
}

export function checkHeaderSizeBudget(headers) {
  let total = 0;
  for (const name of FORWARDED_HEADERS) {
    const val = headers[name];
    if (typeof val === "string") total += Buffer.byteLength(val, "utf8");
  }
  return total <= MAX_COMBINED_HEADER_BYTES;
}

export function arraysEqual(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

export function hasExactSet(components, expected) {
  if (components.length !== expected.length) return false;
  const expectedSet = new Set(expected);
  for (const c of components) {
    if (!expectedSet.has(c)) return false;
  }
  return true;
}
