// Cryptographic primitives for SIWA local verification:
// - EIP-191 personal_sign secp256k1 ecrecover (@noble/curves + @noble/hashes)
// - Native FIPS 204 ML-DSA-65 verification (Node 24+/26+ OpenSSL 3.5+ via node:crypto)
// - Ed25519 + ML-DSA-65 JWS verification for `siwa-read-lease+jws` & `siwa-hello-card+jws`

import crypto from "node:crypto";
import { secp256k1 } from "@noble/curves/secp256k1";
import { keccak_256 } from "@noble/hashes/sha3";

export const MLDSA65_PUBLIC_KEY_BYTES = 1_952;
export const MLDSA65_SIGNATURE_BYTES = 3_309;

// Exact 22-byte SubjectPublicKeyInfo ASN.1 DER prefix for id-ml-dsa-65 (OID 2.16.840.1.101.3.4.3.18).
const MLDSA65_SPKI_PREFIX = Buffer.from("308207b2300b0609608648016503040312038207a100", "hex");

let _mldsa65SupportedCache = null;

export function base64UrlToBytes(str) {
  if (typeof str !== "string" || !str) return null;
  const padLen = (4 - (str.length % 4)) % 4;
  const b64 = str.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat(padLen);
  return new Uint8Array(Buffer.from(b64, "base64"));
}

export function bytesToBase64Url(bytes) {
  return Buffer.from(bytes).toString("base64url");
}

export function bytesToHex(bytes) {
  return Buffer.from(bytes).toString("hex");
}

export function eip191Digest(message) {
  const msgBytes = typeof message === "string" ? Buffer.from(message, "utf8") : Buffer.from(message);
  const prefix = Buffer.from(`\x19Ethereum Signed Message:\n${msgBytes.length}`, "utf8");
  const payload = Buffer.concat([prefix, msgBytes]);
  return keccak_256(payload);
}

/**
 * Recovers the lowercase `0x...` Ethereum address from an EIP-191 `personal_sign`
 * 65-byte `(r || s || v)` signature over `message`. Returns `null` on invalid signature.
 */
export function recoverEip191Address(message, sigBytes) {
  if (!(sigBytes instanceof Uint8Array) || sigBytes.length !== 65) return null;
  const rawV = sigBytes[64];
  let recovery;
  if (rawV === 27 || rawV === 28) {
    recovery = rawV - 27;
  } else if (rawV === 0 || rawV === 1) {
    recovery = rawV;
  } else {
    return null;
  }

  try {
    const digest = eip191Digest(message);
    const compact = sigBytes.subarray(0, 64);
    const sig = secp256k1.Signature.fromCompact(compact).addRecoveryBit(recovery);
    const pubPoint = sig.recoverPublicKey(digest);
    const uncompressed = pubPoint.toRawBytes(false); // 65 bytes: 0x04 || x(32) || y(32)
    const hash = keccak_256(uncompressed.subarray(1));
    return `0x${bytesToHex(hash.subarray(12))}`;
  } catch {
    return null;
  }
}

export function verifyEip191Signature(expectedAddress, message, sigBytes) {
  if (typeof expectedAddress !== "string") return false;
  const recovered = recoverEip191Address(message, sigBytes);
  return recovered !== null && recovered === expectedAddress.toLowerCase();
}

export function derivePqKeyId(rawPublicKey) {
  if (!(rawPublicKey instanceof Uint8Array) || rawPublicKey.length !== MLDSA65_PUBLIC_KEY_BYTES) {
    return null;
  }
  const digest = crypto.createHash("sha256").update(rawPublicKey).digest("hex");
  return `mldsa65:${digest}`;
}

export function wrapMldsa65PublicKey(rawPublicKey) {
  if (!(rawPublicKey instanceof Uint8Array) || rawPublicKey.length !== MLDSA65_PUBLIC_KEY_BYTES) {
    return null;
  }
  const der = Buffer.concat([MLDSA65_SPKI_PREFIX, Buffer.from(rawPublicKey)]);
  return crypto.createPublicKey({ key: der, format: "der", type: "spki" });
}

export function isMldsa65Supported() {
  if (_mldsa65SupportedCache !== null) return _mldsa65SupportedCache;
  try {
    const { publicKey, privateKey } = crypto.generateKeyPairSync("ml-dsa-65");
    const msg = Buffer.from("siwa-probe");
    const sig = crypto.sign(null, msg, privateKey);
    _mldsa65SupportedCache = crypto.verify(null, msg, publicKey, sig) === true;
  } catch {
    _mldsa65SupportedCache = false;
  }
  return _mldsa65SupportedCache;
}

/**
 * Verifies a raw 3,309-byte FIPS 204 ML-DSA-65 signature over `message` against
 * a raw 1,952-byte ML-DSA-65 public key using native Node crypto (OpenSSL 3.5+).
 * Fails closed (`false`) if unsupported or malformed.
 */
export function verifyMldsa65Signature(message, sigBytes, rawPublicKey) {
  if (!(rawPublicKey instanceof Uint8Array) || rawPublicKey.length !== MLDSA65_PUBLIC_KEY_BYTES) {
    return false;
  }
  if (!(sigBytes instanceof Uint8Array) || sigBytes.length !== MLDSA65_SIGNATURE_BYTES) {
    return false;
  }
  if (!isMldsa65Supported()) return false;
  try {
    const keyObj = wrapMldsa65PublicKey(rawPublicKey);
    if (!keyObj) return false;
    const msgBuf = typeof message === "string" ? Buffer.from(message, "utf8") : Buffer.from(message);
    return crypto.verify(null, msgBuf, keyObj, Buffer.from(sigBytes)) === true;
  } catch {
    return false;
  }
}

export function parseCompactJws(token) {
  if (typeof token !== "string") return null;
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  try {
    const headerBytes = base64UrlToBytes(parts[0]);
    const payloadBytes = base64UrlToBytes(parts[1]);
    const sigBytes = base64UrlToBytes(parts[2]);
    if (!headerBytes || !payloadBytes || !sigBytes) return null;
    const header = JSON.parse(Buffer.from(headerBytes).toString("utf8"));
    const payload = JSON.parse(Buffer.from(payloadBytes).toString("utf8"));
    if (!header || typeof header !== "object" || !payload || typeof payload !== "object") return null;
    return {
      header,
      payload,
      signingInput: `${parts[0]}.${parts[1]}`,
      signature: sigBytes,
    };
  } catch {
    return null;
  }
}

/**
 * Verifies a compact JWS (`siwa-read-lease+jws` or `siwa-hello-card+jws`) against
 * a JWKS key set (`keys: [{ kty, crv, x, alg, kid, pub }]`).
 * Supports Ed25519 (`EdDSA`) and FIPS 204 `ML-DSA-65` (`AKP`).
 */
export function verifyJwsWithJwks(token, expectedTyp, jwksKeys, customMldsa65Verify = null) {
  const parsed = parseCompactJws(token);
  if (!parsed) return null;
  const { header, payload, signingInput, signature } = parsed;
  if (header.typ !== expectedTyp) return null;
  if (!Array.isArray(jwksKeys) || jwksKeys.length === 0) return null;

  const candidates = header.kid
    ? jwksKeys.filter((k) => k && k.kid === header.kid)
    : jwksKeys;

  for (const jwk of candidates) {
    try {
      if (header.alg === "EdDSA" && jwk.kty === "OKP" && jwk.crv === "Ed25519" && jwk.x) {
        const keyObj = crypto.createPublicKey({ key: jwk, format: "jwk" });
        if (crypto.verify(null, Buffer.from(signingInput, "utf8"), keyObj, Buffer.from(signature))) {
          return { header, payload, alg: "EdDSA" };
        }
      } else if (header.alg === "ML-DSA-65" && jwk.kty === "AKP" && jwk.alg === "ML-DSA-65" && jwk.pub) {
        const rawPub = base64UrlToBytes(jwk.pub);
        const verifier = customMldsa65Verify || verifyMldsa65Signature;
        if (rawPub && verifier(signingInput, signature, rawPub) === true) {
          return { header, payload, alg: "ML-DSA-65" };
        }
      }
    } catch {
      // try next matching key
    }
  }
  return null;
}
