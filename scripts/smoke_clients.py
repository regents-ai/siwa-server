#!/usr/bin/env python3
"""End-to-end local behavioral verification for:
  - priv/static/agent/siwa_agent.py (S2, M8, M9, M10, M11, Low)
  - priv/static/agent/siwa-agent.mjs (S2, M8, M9, M10, M11, Low)
  - priv/static/site/siwa-site.mjs (M3, Low)
  - priv/static/site/siwa_site.py (Low)
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_AGENT = os.path.join(REPO, "priv/static/agent/siwa_agent.py")
JS_AGENT = os.path.join(REPO, "priv/static/agent/siwa-agent.mjs")
PY_SITE = os.path.join(REPO, "priv/static/site/siwa_site.py")
JS_SITE = os.path.join(REPO, "priv/static/site/siwa-site.mjs")
import shutil as _shutil
_mise = _shutil.which("mise") or os.path.expanduser("~/.local/bin/mise")
if os.path.exists(_mise):
    NODE_BIN = subprocess.check_output([_mise, "which", "node"], cwd=REPO, text=True).strip()
else:
    NODE_BIN = _shutil.which("node") or "node"
PY_BIN = sys.executable

def load_py_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

py_agent = load_py_module("siwa_agent_mod", PY_AGENT)
py_site = load_py_module("siwa_site_mod", PY_SITE)

print("==> 1. M3: siwa-site.mjs imported from extensionless `node server` + Fetch Request check")
with tempfile.TemporaryDirectory() as td:
    srv_file = os.path.join(td, "server.mjs")
    with open(srv_file, "w") as f:
        f.write(
            f'import {{ checkAgent }} from {json.dumps(JS_SITE)};\n'
            'const fakeReq = new Request("http://example.com/hello", { method: "GET" });\n'
            'const res = await checkAgent(fakeReq, { key: "siwa_sk_test" });\n'
            'if (!res.refusal || res.refusal.status !== 401 || res.refusal.code !== "signature_required") {\n'
            '  console.error("BAD", res); process.exit(1);\n'
            '}\n'
            'console.log("SITE_MJS_OK");\n'
        )
    # Test extensionless .js invocation (`node entry`, reproducing M3!)
    srv_js = os.path.join(td, "entry.js")
    with open(srv_js, "w") as f:
        f.write(
            f'import {{ checkAgent }} from {json.dumps(JS_SITE)};\n'
            'console.log("EXTENSIONLESS_OK", typeof checkAgent);\n'
        )
    with open(os.path.join(td, "package.json"), "w") as f:
        f.write('{"type":"module"}\n')
    out1 = subprocess.check_output([NODE_BIN, "server.mjs"], cwd=td, text=True)
    assert "SITE_MJS_OK" in out1, out1
    out2 = subprocess.check_output([NODE_BIN, "entry"], cwd=td, text=True)
    assert "EXTENSIONLESS_OK function" in out2, out2
print("   OK")

print("==> 2. Low: siwa_site.py missing Host and invalid Content-Length return 400 without crashing")
agent_none, ref_no_host = py_site.check_agent(
    "GET", "/a", None, {"x-siwa-signature": "sig1=:abc:"}, b"", key="siwa_sk_test"
)
assert agent_none is None and ref_no_host["status"] == 400 and ref_no_host["code"] == "bad_request", ref_no_host

agent_none2, ref_empty_host = py_site.check_agent(
    "GET", "/a", "   ", {"x-siwa-signature": "sig1=:abc:"}, b"", key="siwa_sk_test"
)
assert agent_none2 is None and ref_empty_host["status"] == 400 and ref_empty_host["code"] == "bad_request", ref_empty_host

# Test raw HTTP/1.0 request with no Host header & invalid Content-Length against siwa_site.py's built-in Handler
site_srv = ThreadingHTTPServer(("127.0.0.1", 0), py_site.PracticeSite)
site_port = site_srv.server_address[1]
threading.Thread(target=site_srv.serve_forever, daemon=True).start()
def recv_all(sock):
    chunks = []
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
        chunks.append(chunk)
    return b"".join(chunks).decode()

try:
    with socket.create_connection(("127.0.0.1", site_port), timeout=5) as s:
        s.sendall(b"GET /test HTTP/1.0\r\nX-SIWA-Signature: sig1=:abc:\r\n\r\n")
        resp = recv_all(s)
    assert "400" in resp.splitlines()[0] and "bad_request" in resp, resp

    with socket.create_connection(("127.0.0.1", site_port), timeout=5) as s:
        s.sendall(b"POST /test HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\nContent-Length: nope\r\n\r\n")
        resp = recv_all(s)
    assert "400" in resp.splitlines()[0] and "bad_request" in resp, resp
finally:
    site_srv.shutdown()
print("   OK")

print("==> 3. M11: Both Python & Node key-helper strictly validate Base ERC-8004 register(string) tx")
REGISTRY = "0x8004a169fb4a3325136eb29fa0ceb6d2e539a432"
GOOD_CALLDATA = "0xf2c298be" + "00" * 64
BAD_CALLDATA = "0xa9059cbb" + "00" * 64  # ERC-20 transfer
BASE_TX = {
    "chainId": "0x2105",
    "nonce": "0x0",
    "maxPriorityFeePerGas": hex(1_000_000),
    "maxFeePerGas": hex(2_000_000),
    "gas": hex(100_000),
    "to": REGISTRY,
    "value": "0x0",
    "data": GOOD_CALLDATA,
}
test_priv = "0x" + "11" * 32

# Python validation directly on validate_registration_transaction (+ sign_transaction_with if eth_account installed)
assert py_agent.validate_registration_transaction(dict(BASE_TX)) == BASE_TX

for label, mut in [
    ("non-zero value", {"value": "0x1"}),
    ("wrong to", {"to": "0x" + "22" * 20}),
    ("wrong chainId", {"chainId": "0x1"}),
    ("wrong selector", {"data": BAD_CALLDATA}),
    ("empty data", {"data": "0x"}),
]:
    bad_tx = dict(BASE_TX, **mut)
    try:
        py_agent.validate_registration_transaction(bad_tx)
        raise AssertionError(f"Python validate_registration_transaction should have rejected {label}")
    except (ValueError, TypeError, py_agent.SiwaError):
        pass

# Node validation via subprocess importing validateRegistrationTransaction
node_m11_code = f"""
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "siwa-m11-"));
const src = fs.readFileSync({json.dumps(JS_AGENT)}, "utf8");
const patched = src.replace(/main\\(process\\.argv\\.slice\\(2\\)\\)[\\s\\S]*$/, "\\nexport {{ validateRegistrationTransaction, signTransactionWith, signedHeaders, shellQuote, SiwaError }};\\n");
const modPath = path.join(tmp, "mod.mjs");
fs.writeFileSync(modPath, patched);
const mod = await import("file://" + modPath);

const baseTx = {json.dumps(BASE_TX)};
mod.validateRegistrationTransaction({{ ...baseTx }});

for (const [label, mut] of [
  ["non-zero value", {{ value: "0x1" }}],
  ["wrong to", {{ to: "0x" + "22".repeat(20) }}],
  ["wrong chainId", {{ chainId: "0x1" }}],
  ["wrong selector", {{ data: {json.dumps(BAD_CALLDATA)} }}],
  ["empty data", {{ data: "0x" }}],
]) {{
  let threw = false;
  try {{
    mod.validateRegistrationTransaction({{ ...baseTx, ...mut }});
  }} catch (err) {{
    threw = true;
  }}
  if (!threw) throw new Error("Node validateRegistrationTransaction failed to reject " + label);
}}
fs.rmSync(tmp, {{ recursive: true, force: true }});
console.log("NODE_M11_OK");
"""
out_m11 = subprocess.check_output([NODE_BIN, "--input-type=module", "-e", node_m11_code], text=True)
assert "NODE_M11_OK" in out_m11, out_m11
print("   OK")

print("==> 4. S2 + M10 + Low(L1 gas fee): Both Python & Node register-agent against flaky mock broker & Base RPC")
class MockState:
    def __init__(self):
        self.tx_sent = 0
        self.registered_mode = "502"  # "502", "429", "drop", "ok"
        self.l1_fee_wei = 500_000_000_000  # 0.0000005 ETH
        self.balance_wei = 10_000_000_000_000_000  # 0.01 ETH
        self.last_registered_body = None
        self.l1_oracle_called = False

state = MockState()

class MockHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        if self.path == "/echo-headers":
            hdrs = {k.lower(): self.headers.get_all(k) for k in self.headers.keys()}
            payload = json.dumps({"headers": hdrs}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        body = json.loads(raw.decode() or "{}")

        if self.path == "/rpc":
            method = body.get("method")
            params = body.get("params", [])
            rpc_id = body.get("id", 1)
            result = "0x0"
            if method == "eth_getTransactionCount":
                result = "0x0"
            elif method == "eth_getBlockByNumber":
                result = {"baseFeePerGas": hex(1_000_000)}
            elif method == "eth_maxPriorityFeePerGas":
                result = hex(1_000_000)
            elif method == "eth_estimateGas":
                result = hex(100_000)
            elif method == "eth_getBalance":
                result = hex(state.balance_wei)
            elif method == "eth_call":
                call_obj = params[0] if params else {}
                to = (call_obj.get("to") or "").lower()
                data = (call_obj.get("data") or "").lower()
                if to == "0x420000000000000000000000000000000000000f" and data.startswith("0xf1c7a58b"):
                    state.l1_oracle_called = True
                    result = "0x" + format(state.l1_fee_wei, "064x")
            elif method == "eth_sendRawTransaction":
                state.tx_sent += 1
                result = "0x" + "ab" * 32
            payload = json.dumps({"jsonrpc": "2.0", "id": rpc_id, "result": result}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if self.path == "/api/shared/siwa/agent/register-step":
            payload = json.dumps({
                "code": "registration_step",
                "data": {
                    "profileId": "prof_1",
                    "profileUrl": "https://siwa.regents.sh/agents/prof_1",
                    "agentUri": "https://siwa.regents.sh/agents/prof_1",
                    "agentRegistry": f"eip155:8453:{REGISTRY}",
                    "chainId": 8453,
                    "from": body["wallet_address"],
                    "to": REGISTRY,
                    "data": GOOD_CALLDATA,
                    "value": "0x0",
                }
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if self.path == "/api/shared/siwa/agent/registered":
            state.last_registered_body = body
            if state.registered_mode == "drop":
                self.connection.close()
                return
            if state.registered_mode == "502":
                payload = json.dumps({"error": {"code": "agent_registration_lookup_failed", "message": "rpc hiccup"}}).encode()
                self.send_response(502)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if state.registered_mode == "429":
                payload = json.dumps({"error": {"code": "rate_limited", "message": "slow down"}}).encode()
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            payload = json.dumps({
                "code": "agent_registered",
                "data": {"agentId": "42", "txHash": body["tx_hash"], "agentRegistry": f"eip155:8453:{REGISTRY}"}
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if self.path == "/api/shared/siwa/pq/enroll-challenge":
            pub_raw = __import__("base64").b64decode(body["public_key"])
            assert len(pub_raw) == 1952, f"expected 1952B pub, got {len(pub_raw)}"
            pq_kid = "mldsa65:" + __import__("hashlib").sha256(pub_raw).hexdigest()
            state.pq_challenge = {
                "subject": f"eip155:{body['chain_id']}:{body['wallet_address'].lower()}",
                "walletAddress": body["wallet_address"].lower(),
                "chainId": body["chain_id"],
                "algorithm": "mldsa65",
                "pqKeyId": pq_kid,
                "nonce": "a" * 32,
                "message": f"SIWA v3 Post-Quantum Credential Enrollment\nPQ Key ID: {pq_kid}",
                "pqSigningPrefix": "siwa-v3-enroll\n",
                "issuedAt": "2026-12-10T00:00:00Z",
                "expiresAt": "2099-01-01T00:00:00Z",
            }
            payload = json.dumps({"code": "pq_enroll_challenge_issued", "data": state.pq_challenge}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if self.path == "/api/shared/siwa/pq/enroll":
            pq_sig = __import__("base64").b64decode(body["pq_signature"])
            assert len(pq_sig) == 3309, f"expected 3309B sig, got {len(pq_sig)}"
            state.last_pq_enroll = body
            payload = json.dumps({
                "code": "pq_credential_enrolled",
                "data": {
                    "id": "00000000-0000-0000-0000-000000000001",
                    "subject": state.pq_challenge["subject"],
                    "walletAddress": state.pq_challenge["walletAddress"],
                    "chainId": state.pq_challenge["chainId"],
                    "pqKeyId": state.pq_challenge["pqKeyId"],
                    "algorithm": "mldsa65",
                    "algVersion": 1,
                    "policy": "hybrid_both",
                    "eccVerificationMethod": "eoa_recovery",
                    "enrolledAt": "2026-12-10T00:00:01Z",
                },
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if self.path == "/slow":
            time.sleep(2.5)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")
            return

        if self.path == "/echo-headers":
            hdrs = {k.lower(): self.headers.get_all(k) for k in self.headers.keys()}
            payload = json.dumps({"headers": hdrs}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        self.send_response(404)
        self.end_headers()

    def log_message(self, *args):
        pass

mock_srv = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
mock_port = mock_srv.server_address[1]
base_url = f"http://127.0.0.1:{mock_port}"
threading.Thread(target=mock_srv.serve_forever, daemon=True).start()

try:
    tricky_name = "Bot$HOME`uname`"
    tricky_desc = "Costs $5 & `echo pwned` 'quoted'"

    # Spin up a mock key-helper socket on a unique random address so BOTH Python & Node CLIs
    # run register-agent / whoami / request end-to-end with zero external crypto packages.
    test_addr = "0x" + os.urandom(20).hex()
    key_obj_cli = {"address": test_addr, "chain_id": 8453, "locked": True}
    cli_sock_path = py_agent.helper_socket(key_obj_cli)
    if os.path.exists(cli_sock_path):
        os.unlink(cli_sock_path)
    helper_stop = threading.Event()

    def serve_cli_helper():
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(cli_sock_path)
        srv.listen(16)
        srv.settimeout(0.2)
        try:
            while not helper_stop.is_set():
                try:
                    conn, _ = srv.accept()
                except TimeoutError:
                    continue
                with conn:
                    line = conn.makefile("rb").readline()
                    if not line:
                        continue
                    req = json.loads(line.decode())
                    op = req.get("op")
                    if op == "address":
                        ans = {"address": test_addr}
                    elif op == "sign_message":
                        ans = {"signature": "0x" + "aa" * 65}
                    elif op == "sign_transaction":
                        py_agent.validate_registration_transaction(req["transaction"])
                        ans = {"raw": "0x02f86c" + "00" * 60}
                    else:
                        ans = {"error": f"unknown op {op}"}
                    conn.sendall((json.dumps(ans) + "\n").encode())
        finally:
            srv.close()

    helper_thread = threading.Thread(target=serve_cli_helper, daemon=True)
    helper_thread.start()
    time.sleep(0.05)

    # Create a tiny local mock `viem` package in a temp dir so Node `register-agent` exercises
    # its real `sendRegistration` / `estimateBaseL1Fee` / `registerAgent` paths against our mock RPC!
    viem_root = tempfile.mkdtemp(prefix="siwa-mock-viem-")
    viem_dir = os.path.join(viem_root, "node_modules", "viem")
    os.makedirs(viem_dir, exist_ok=True)
    with open(os.path.join(viem_dir, "package.json"), "w") as f:
        json.dump({
            "name": "viem",
            "type": "module",
            "exports": {".": "./index.mjs", "./chains": "./chains.mjs"}
        }, f)
    with open(os.path.join(viem_dir, "chains.mjs"), "w") as f:
        f.write("export const base = { id: 8453, name: 'Base' };\n")
    with open(os.path.join(viem_dir, "index.mjs"), "w") as f:
        f.write("""
export function http(url) { return url; }
export function createPublicClient({ transport: url }) {
  async function rpc(method, params) {
    const r = await fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    });
    const j = await r.json();
    return j.result;
  }
  return {
    async estimateGas(c) { return BigInt(await rpc("eth_estimateGas", [{ from: c.account, to: c.to, data: c.data, value: "0x" + c.value.toString(16) }])); },
    async estimateFeesPerGas() {
      const tip = BigInt(await rpc("eth_maxPriorityFeePerGas", []));
      const blk = await rpc("eth_getBlockByNumber", ["latest", false]);
      const baseFee = BigInt(blk.baseFeePerGas);
      return { maxPriorityFeePerGas: tip, maxFeePerGas: baseFee * 2n + tip };
    },
    async call({ to, data }) { return { data: await rpc("eth_call", [{ to, data }, "latest"]) }; },
    async getBalance({ address }) { return BigInt(await rpc("eth_getBalance", [address, "latest"])); },
    async getTransactionCount({ address, blockTag }) { return Number(BigInt(await rpc("eth_getTransactionCount", [address, blockTag]))); },
    async sendRawTransaction({ serializedTransaction }) { return rpc("eth_sendRawTransaction", [serializedTransaction]); },
  };
}
""")
    # Copy siwa-agent.mjs inside viem_root so Node's ESM resolver finds viem_root/node_modules/viem!
    import shutil
    node_agent_copy = os.path.join(viem_root, "siwa-agent.mjs")
    shutil.copyfile(JS_AGENT, node_agent_copy)

    try:
      for lang, cmd_prefix in [("Python", [PY_BIN, PY_AGENT]), ("Node", [NODE_BIN, node_agent_copy])]:
        with tempfile.TemporaryDirectory() as td:
            env = dict(os.environ, SIWA_AGENT_HOME=td, SIWA_BROKER=base_url, SIWA_BASE_RPC=f"{base_url}/rpc")
            with open(os.path.join(td, "key.json"), "w") as f:
                json.dump(key_obj_cli, f)

            # A. Low: Base L1 data fee check! Balance covers L2 fee (~300M wei) but NOT L1 fee (500B wei)
            state.balance_wei = 10_000_000_000  # plenty for L2, too small for L1
            state.l1_oracle_called = False
            state.tx_sent = 0
            r_lowbal = subprocess.run(
                cmd_prefix + ["register-agent", "--name", "LowBal", "--description", "Desc"],
                env=env, capture_output=True, text=True
            )
            assert r_lowbal.returncode != 0, f"{lang} should reject insufficient balance for L1+L2 fee: {r_lowbal.stdout} {r_lowbal.stderr}"
            assert state.l1_oracle_called, f"{lang} did not query Base GasPriceOracle L1 data fee!"
            assert state.tx_sent == 0, f"{lang} sent tx despite insufficient balance!"

            # B. S2 + M10: Funded wallet, /agent/registered returns 502 (and also test 429 and drop)
            state.balance_wei = 10_000_000_000_000_000
            for mode in ["502", "429", "drop"]:
                state.registered_mode = mode
                state.tx_sent = 0
                r_fail = subprocess.run(
                    cmd_prefix + [
                        "register-agent",
                        "--name", tricky_name,
                        "--description", tricky_desc,
                    ],
                    env=env, capture_output=True, text=True
                )
                assert r_fail.returncode != 0, f"{lang} ({mode}) should fail non-zero"
                assert state.tx_sent == 1, f"{lang} ({mode}) should send exactly 1 tx"
                expected_hash = "0x" + "ab" * 32
                assert expected_hash in r_fail.stderr, f"{lang} ({mode}) stderr missing txHash: {r_fail.stderr!r}"
                assert "--tx-hash" in r_fail.stderr, f"{lang} ({mode}) stderr missing --tx-hash: {r_fail.stderr!r}"
                # Extract the JSON line containing the error / then command
                err_json = None
                for candidate in (r_fail.stdout.strip(), r_fail.stderr.strip()):
                    if not candidate:
                        continue
                    try:
                        err_json = json.loads(candidate)
                        break
                    except json.JSONDecodeError:
                        for line in reversed(candidate.splitlines()):
                            try:
                                err_json = json.loads(line)
                                break
                            except json.JSONDecodeError:
                                pass
                    if err_json is not None:
                        break
                assert err_json is not None, f"{lang} ({mode}) could not parse JSON from stdout={r_fail.stdout!r} stderr={r_fail.stderr!r}"
                assert expected_hash in json.dumps(err_json), f"{lang} ({mode}) JSON missing txHash: {err_json}"
                # Find the `then` command either at top-level or inside hint/error
                then_cmd = err_json.get("then") or (err_json.get("error", {}).get("then") if isinstance(err_json.get("error"), dict) else None)
                if not then_cmd:
                    # Extract command starting with `uv run siwa_agent.py` or `node siwa-agent.mjs` from hint or stderr
                    for blob in (str(err_json.get("hint", "")), r_fail.stderr):
                        for line in blob.splitlines():
                            if "register-agent" in line and "--tx-hash" in line:
                                then_cmd = line.strip()
                                break
                        if then_cmd:
                            break
                assert then_cmd and expected_hash in then_cmd and "--tx-hash" in then_cmd, f"{lang} ({mode}) missing then: err_json={err_json} stderr={r_fail.stderr!r}"

                # M10: Execute `then` through real /bin/sh with the actual script path to prove `$` & backticks are NEVER expanded!
                state.registered_mode = "ok"
                state.tx_sent = 0
                state.last_registered_body = None
                # Locate where the command begins inside `then_cmd`
                marker = "uv run siwa_agent.py" if lang == "Python" else "node siwa-agent.mjs"
                if marker not in then_cmd and lang == "Python":
                    marker = "python3 siwa_agent.py"
                assert marker in then_cmd, f"{lang} marker {marker!r} not in {then_cmd!r}"
                idx = then_cmd.index(marker)
                # Trim any trailing prose if embedded in a sentence
                cmd_part = then_cmd[idx:]
                runnable = " ".join(shlex.quote(x) for x in cmd_prefix) + cmd_part[len(marker):]
                r_retry = subprocess.run(["/bin/sh", "-c", runnable], env=env, capture_output=True, text=True)
                assert r_retry.returncode == 0, f"{lang} ({mode}) follow-up command failed: cmd={runnable!r} stdout={r_retry.stdout!r} stderr={r_retry.stderr!r}"
                assert state.tx_sent == 0, f"{lang} ({mode}) follow-up command sent a SECOND tx!"
                assert state.last_registered_body["name"] == tricky_name, f"{lang} ({mode}) M10 mangled name: {state.last_registered_body}"
                assert state.last_registered_body["description"] == tricky_desc, f"{lang} ({mode}) M10 mangled description: {state.last_registered_body}"

            # C. Low: whoami survives stray .DS_Store & junk files in receipts/
            receipts_dir = os.path.join(td, "receipts")
            os.makedirs(receipts_dir, exist_ok=True)
            with open(os.path.join(receipts_dir, ".DS_Store"), "wb") as f:
                f.write(b"\x00\x00\x00\x01Bud1\xff\xfe")
            with open(os.path.join(receipts_dir, "stray.txt"), "w") as f:
                f.write("not json")
            r_who = subprocess.run(cmd_prefix + ["whoami"], env=env, capture_output=True, text=True)
            assert r_who.returncode == 0, f"{lang} whoami crashed on .DS_Store: {r_who.stdout} {r_who.stderr}"

            # D. M8 + Low: invalid --header without = and URL with space -> exit 2, never "network blocks the host"
            r_hdr = subprocess.run(
                cmd_prefix + ["request", "GET", f"{base_url}/echo-headers", "--handle", "demo", "--header", "NoEqualsHere"],
                env=env, capture_output=True, text=True
            )
            assert r_hdr.returncode == 2, f"{lang} bad header should exit 2, got {r_hdr.returncode}: {r_hdr.stdout} {r_hdr.stderr}"
            assert "blocks " not in (r_hdr.stdout + r_hdr.stderr).lower(), f"{lang} blamed network on bad header"

            r_url = subprocess.run(
                cmd_prefix + ["request", "GET", f"{base_url}/has space", "--handle", "demo"],
                env=env, capture_output=True, text=True
            )
            assert r_url.returncode == 2, f"{lang} space URL should exit 2, got {r_url.returncode}: {r_url.stdout} {r_url.stderr}"
            assert "blocks " not in (r_url.stdout + r_url.stderr).lower(), f"{lang} blamed network on bad URL"

            print(f"   OK ({lang}: S2, M8 local errors, M10 shell quoting, L1 gas fee, whoami .DS_Store)")
    finally:
        shutil.rmtree(viem_root, ignore_errors=True)
        helper_stop.set()
        helper_thread.join(timeout=2)
        if os.path.exists(cli_sock_path):
            os.unlink(cli_sock_path)

    print("==> 5. M8 timeout + M9 Touch ID timestamp + Low(Content-Type & chain_id receipt cache)")
    orig_urlopen = py_agent.urllib.request.urlopen
    def fast_timeout_urlopen(req, timeout=30):
        return orig_urlopen(req, timeout=0.3)
    py_agent.urllib.request.urlopen = fast_timeout_urlopen
    try:
        try:
            py_agent.http_json("POST", f"{base_url}/slow", b"{}")
            raise AssertionError("Expected timeout")
        except py_agent.Unreachable as e:
            assert e.timed_out is True, e
            hint = py_agent.network_hint(e.host, timed_out=e.timed_out)
            assert "blocks " not in hint.lower(), hint
            assert "timed out" in hint.lower() and "may already have landed" in hint.lower(), hint
    finally:
        py_agent.urllib.request.urlopen = orig_urlopen

    # Python M9: locked key delays 2.1s on address -> `created` must be >= after unlock!
    with tempfile.TemporaryDirectory() as td:
        sock_path = os.path.join(td, "helper.sock")
        unlock_finished_at = [0]

        def fake_helper():
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(sock_path)
            srv.listen(5)
            c1, _ = srv.accept()
            req1 = json.loads(c1.recv(4096).decode())
            assert req1["op"] == "address", req1
            time.sleep(2.1)
            unlock_finished_at[0] = int(time.time())
            c1.sendall((json.dumps({"address": "0x" + "11" * 20}) + "\n").encode())
            c1.close()
            c2, _ = srv.accept()
            req2 = json.loads(c2.recv(4096).decode())
            assert req2["op"] == "sign_message", req2
            c2.sendall((json.dumps({"signature": "0x" + "aa" * 65}) + "\n").encode())
            c2.close()
            srv.close()

        t = threading.Thread(target=fake_helper, daemon=True)
        t.start()
        time.sleep(0.05)

        key_obj = {"address": "0x" + "11" * 20, "chain_id": 8453, "locked": True}
        receipt_obj = {"receipt": "fake.receipt.jwt", "key_id": "0x" + "11" * 20}
        orig_hs = py_agent.helper_socket
        py_agent.helper_socket = lambda k: sock_path
        try:
            before = int(time.time())
            hdrs = py_agent.signed_headers(
                key_obj, receipt_obj, "GET", "https://example.com/a", None
            )
            sig_in = hdrs.get("x-siwa-signature-input") or hdrs.get("X-SIWA-Signature-Input")
            import re
            created = int(re.search(r"created=(\d+)", sig_in).group(1))
            assert created >= unlock_finished_at[0], f"Python M9: created={created} was BEFORE unlock={unlock_finished_at[0]} (before={before})"
        finally:
            py_agent.helper_socket = orig_hs
        t.join(timeout=2)

    # Python & Node: chain_id receipt invalidation + custom Content-Type not duplicated
    with tempfile.TemporaryDirectory() as td:
        k = {"address": "0x" + "11" * 20, "chain_id": 8453, "locked": True}
        with open(os.path.join(td, "key.json"), "w") as f:
            json.dump(k, f)
        os.makedirs(os.path.join(td, "receipts"), exist_ok=True)
        with open(os.path.join(td, "receipts", "demo.json"), "w") as f:
            json.dump({
                "audience": "demo",
                "address": k["address"],
                "chain_id": 8453,
                "receipt": "hdr.payload.sig",
                "receipt_expires_at": "2099-01-01T00:00:00Z"
            }, f)
        cfg = {"home": td, "broker": base_url, "base_rpc": f"{base_url}/rpc"}
        assert py_agent.load_receipt(cfg, dict(k, chain_id=8453), "demo") is not None
        assert py_agent.load_receipt(cfg, dict(k, chain_id=1), "demo") is None

        py_status, py_body = py_agent.http_json(
            "POST", f"{base_url}/echo-headers", b"hello", {"Content-Type": "text/plain"}
        )
        assert py_status == 200
        py_ct = py_body["headers"]["content-type"]
        assert py_ct == ["text/plain"], f"Python Content-Type duplicated: {py_ct}"

        node_misc = f"""
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "siwa-misc-"));
const src = fs.readFileSync({json.dumps(JS_AGENT)}, "utf8");
const patched = src.replace(/main\\(process\\.argv\\.slice\\(2\\)\\)[\\s\\S]*$/, "\\nexport {{ signedHeaders, loadReceipt, httpJson, helperSocket }};\\n");
const modPath = path.join(tmp, "mod.mjs");
fs.writeFileSync(modPath, patched);
const mod = await import("file://" + modPath);

// 1. chain_id receipt invalidation
const cfg = {{ home: tmp, broker: {json.dumps(base_url)}, baseRpc: {json.dumps(base_url + "/rpc")} }};
const addr = "0x" + "11".repeat(20);
fs.mkdirSync(path.join(tmp, "receipts"), {{ recursive: true }});
fs.writeFileSync(path.join(tmp, "receipts", "demo.json"), JSON.stringify({{
  audience: "demo",
  address: addr,
  chain_id: 8453,
  receipt: "a.b.c",
  receipt_expires_at: "2099-01-01T00:00:00Z"
}}));
if (!mod.loadReceipt(cfg, {{ address: addr, chain_id: 8453 }}, "demo")) throw new Error("expected receipt for 8453");
if (mod.loadReceipt(cfg, {{ address: addr, chain_id: 1 }}, "demo")) throw new Error("expected null for chain 1");

// 2. Custom Content-Type not merged with application/json
const echoRes = await mod.httpJson(
  "POST", {json.dumps(base_url + "/echo-headers")},
  "hello",
  {{ "Content-Type": "text/plain" }}
);
if (JSON.stringify(echoRes.body.headers["content-type"]) !== JSON.stringify(["text/plain"])) {{
  throw new Error("Content-Type duplicated: " + JSON.stringify(echoRes.body.headers["content-type"]));
}}

// 3. M9: locked key pre-unlocks before capturing created timestamp
const fakeKey = {{ address: addr, chain_id: 8453, locked: true }};
const sockPath = mod.helperSocket(fakeKey);
try {{ fs.unlinkSync(sockPath); }} catch {{}}
let unlockedAt = 0;
let reqNum = 0;
const srv = net.createServer((conn) => {{
  let buf = "";
  conn.on("data", (chunk) => {{
    buf += chunk.toString();
    if (!buf.includes("\\n")) return;
    const req = JSON.parse(buf.trim());
    reqNum += 1;
    if (reqNum === 1) {{
      if (req.op !== "address") throw new Error("expected address op first, got " + req.op);
      setTimeout(() => {{
        unlockedAt = Math.floor(Date.now() / 1000);
        conn.end(JSON.stringify({{ address: addr }}) + "\\n");
      }}, 2100);
    }} else {{
      if (req.op !== "sign_message") throw new Error("expected sign_message op second, got " + req.op);
      conn.end(JSON.stringify({{ signature: "0x" + "aa".repeat(65) }}) + "\\n");
    }}
  }});
}});
await new Promise((res) => srv.listen(sockPath, res));
const hdrs = await mod.signedHeaders(
  fakeKey,
  {{ receipt: "fake.receipt", key_id: addr }},
  "GET", "https://example.com/a", undefined
);
srv.close();
try {{ fs.unlinkSync(sockPath); }} catch {{}}
const sigIn = hdrs["x-siwa-signature-input"] ?? hdrs["X-SIWA-Signature-Input"];
const m = sigIn.match(/created=(\\d+)/);
const created = Number(m[1]);
if (created < unlockedAt) {{
  throw new Error(`Node M9 failed: created=${{created}} < unlockedAt=${{unlockedAt}}`);
}}

fs.rmSync(tmp, {{ recursive: true, force: true }});
console.log("NODE_MISC_OK");
"""
        out_misc = subprocess.check_output([NODE_BIN, "--input-type=module", "-e", node_misc], text=True)
        assert "NODE_MISC_OK" in out_misc, out_misc

    print("   OK (Python & Node: timeout, M9 Touch ID timestamp, chain_id receipt cache, Content-Type)")

    print("==> 6. SIWA v3 PQ: HELP parity, site helper header forwarding, Node/Python pq-enroll & OTP 29 hybrid interop")
    # 6a. Site helpers both forward x-siwa-pq-key-id
    assert "x-siwa-pq-key-id" in py_site.SIGNED_HEADERS, "siwa_site.py missing x-siwa-pq-key-id"
    assert '"x-siwa-pq-key-id"' in open(JS_SITE, encoding="utf-8").read(), "siwa-site.mjs missing x-siwa-pq-key-id"

    # 6b. HELP text parity between Python and Node clients (accounting for the two intentional
    # Node-only ML-DSA-65 runtime notes verified by SiwaServer.AgentClientsTest).
    py_help_out = subprocess.check_output([PY_BIN, PY_AGENT, "--help"], text=True)
    js_help_out = subprocess.check_output([NODE_BIN, JS_AGENT, "--help"], text=True)
    py_help_body = py_help_out.split("\n\n", 1)[1]
    js_help_body = js_help_out.split("\n\n", 1)[1]
    node_only_lines = [
        "  (Node 25+ for native ML-DSA-65; optional @noble/post-quantum fallback is unverified)",
        "                                   does not verify local ML-DSA-65 signing",
    ]
    js_lines = js_help_body.splitlines()
    for note_line in node_only_lines:
        assert note_line in js_lines, f"Expected Node-specific PQ help line missing: {note_line!r}"
        js_lines.remove(note_line)
    js_help_normalized = "\n".join(js_lines) + ("\n" if js_help_body.endswith("\n") else "")
    assert py_help_body == js_help_normalized, (
        f"HELP mismatch between Python and Node clients!\nPY:\n{py_help_body}\nJS:\n{js_help_normalized}"
    )

    # 6c. Cross-language pq-enroll (Node native ML-DSA-65) + shared pq_key.json + Python (uv) & Node hybrid signing -> OTP 29 verification!
    uv_bin = _shutil.which("uv") or os.path.expanduser("~/.local/bin/uv")
    assert uv_bin and os.path.exists(uv_bin), "uv required to test Python ML-DSA-65 client"

    # Use a real deterministic secp256k1 test key (never used on chain) via a simple Python signer helper
    test_eth_priv = "0x" + "22" * 32
    derive_addr_py = (
        "from eth_account import Account; "
        f"print(Account.from_key({test_eth_priv!r}).address.lower())"
    )
    pq_eth_addr = subprocess.check_output(
        [uv_bin, "run", "--with", "eth-account>=0.13", "python", "-c", derive_addr_py],
        text=True,
    ).strip()

    with tempfile.TemporaryDirectory() as td:
        signer_script = os.path.join(td, "sign.py")
        with open(signer_script, "w", encoding="utf-8") as f:
            f.write(
                "import os\n"
                "from eth_account import Account\n"
                "from eth_account.messages import encode_defunct\n"
                f"s = Account.sign_message(encode_defunct(text=os.environ['SIWA_MESSAGE']), private_key={test_eth_priv!r})\n"
                "print('0x' + s.signature.hex().removeprefix('0x'))\n"
            )
        signer_cmd = f"{shlex.quote(uv_bin)} run --with 'eth-account>=0.13' python {shlex.quote(signer_script)}"
        env_pq = dict(os.environ, SIWA_AGENT_HOME=td, SIWA_BROKER=base_url)

        # Configure wallet via Node client, enroll PQ key via Node native ML-DSA-65
        subprocess.check_output(
            [NODE_BIN, JS_AGENT, "use-wallet", pq_eth_addr, "--signer", signer_cmd],
            env=env_pq,
            text=True,
        )
        enroll_out = subprocess.check_output([NODE_BIN, JS_AGENT, "pq-enroll"], env=env_pq, text=True)
        enroll_json = json.loads(enroll_out)
        assert enroll_json["status"] == 200 and enroll_json["body"]["code"] == "pq_credential_enrolled", enroll_json

        pq_file = os.path.join(td, "pq_key.json")
        assert os.path.exists(pq_file), "pq_key.json not written"
        assert (os.stat(pq_file).st_mode & 0o777) == 0o600, f"pq_key.json mode must be 0600, got {oct(os.stat(pq_file).st_mode)}"
        pq_saved = json.loads(open(pq_file, encoding="utf-8").read())

        # Both Node and Python whoami show the exact same enrolled pq_key_id
        for label, cmd in [("Node", [NODE_BIN, JS_AGENT]), ("Python", [uv_bin, "run", PY_AGENT])]:
            who = json.loads(subprocess.check_output(cmd + ["whoami"], env=env_pq, text=True))
            assert who.get("pq", {}).get("pq_key_id") == pq_saved["pq_key_id"], f"{label} whoami missing pq: {who}"

        # Seed a cached receipt for practice handle `demo` so `headers` signs locally with both Node & Python!
        os.makedirs(os.path.join(td, "receipts"), exist_ok=True)
        with open(os.path.join(td, "receipts", "demo.json"), "w", encoding="utf-8") as f:
            json.dump({
                "address": pq_eth_addr,
                "chain_id": 8453,
                "audience": "demo",
                "receipt": "smoke.fake.receipt",
                "receipt_expires_at": "2099-01-01T00:00:00Z",
                "key_id": pq_eth_addr,
            }, f)

        node_hdrs = json.loads(
            subprocess.check_output(
                [NODE_BIN, JS_AGENT, "headers", "POST", "http://localhost:4000/api/hello", "--handle", "demo", "--body", '{"hi":1}'],
                env=env_pq,
                text=True,
            )
        )
        py_hdrs = json.loads(
            subprocess.check_output(
                [uv_bin, "run", PY_AGENT, "headers", "POST", "http://localhost:4000/api/hello", "--handle", "demo", "--body", '{"hi":1}'],
                env=env_pq,
                text=True,
            )
        )

        # Verify BOTH Node-signed AND Python-signed hybrid headers directly with OTP 29 Siwa.HybridRequestAuth!
        verify_payload = {
            "pub_b64": pq_saved["public_key_b64"],
            "pq_key_id": pq_saved["pq_key_id"],
            "wallet": pq_eth_addr,
            "node_headers": node_hdrs,
            "py_headers": py_hdrs,
        }
        verify_file = os.path.join(td, "verify.json")
        with open(verify_file, "w", encoding="utf-8") as f:
            json.dump(verify_payload, f)

        ex_check = (
            f'data = File.read!({json.dumps(verify_file)}) |> Jason.decode!(); '
            'pub = Base.decode64!(data["pub_b64"]); '
            'for {lang, hdrs} <- [{"node", data["node_headers"]}, {"python", data["py_headers"]}] do '
            '  {:ok, res} = Siwa.HybridRequestAuth.verify_request('
            '    %{method: "POST", path: "/api/hello", authority: "localhost:4000", body: ~s({"hi":1}), headers: hdrs}, '
            '    agent_policy: :hybrid_both, high_water_policy: :hybrid_both, pq_public_key: pub, '
            '    expected_pq_key_id: data["pq_key_id"], expected_wallet: data["wallet"], '
            '    expected_chain_id: 8453, authorities: ["localhost:4000"]'
            '  ); '
            '  unless res.effective_policy == :hybrid_both and res.ecc_method == :eoa_recovery do '
            '    raise "Unexpected result for #{lang}: #{inspect(res)}" '
            '  end; '
            'end; '
            'IO.puts("CROSS_LANG_V3_OTP29_OK")'
        )
        mix_cmd = ([_mise, "exec", "--"] if os.path.exists(_mise) else []) + ["mix", "run", "--no-start", "-e", ex_check]
        otp_out = subprocess.check_output(mix_cmd, cwd=REPO, text=True)
        assert "CROSS_LANG_V3_OTP29_OK" in otp_out, otp_out

    print("   OK (SIWA v3: HELP parity, site helpers, Node+Python shared pq_key.json -> OTP 29 HybridRequestAuth)")

    print("==> 7. 8A regression: zero-dep site helpers NEVER bypass http-verify when readOnly=True")
    verify_hits = {"count": 0}

    class VerifyCounterHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            body = json.loads(raw.decode() or "{}")
            verify_hits["count"] += 1
            sig = body.get("headers", {}).get("x-siwa-signature", "")
            if "forged" in sig:
                payload = json.dumps({
                    "error": {"code": "signature_invalid", "message": "signature does not match wallet"}
                }).encode()
                self.send_response(401)
            else:
                payload = json.dumps({
                    "code": "http_envelope_valid",
                    "data": {
                        "verified": True,
                        "subject": "eip155:8453:0x1111111111111111111111111111111111111111",
                        "walletAddress": "0x1111111111111111111111111111111111111111",
                        "chainId": 8453,
                        "verificationMethod": "eoa_recovery",
                        "effectivePolicy": "ecc_only",
                        "leaseExpiresAt": "2099-01-01T00:00:00Z",
                        "agentRegistration": None,
                        "agentBook": None,
                    },
                }).encode()
                self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, fmt, *args):
            pass

    cnt_srv = ThreadingHTTPServer(("127.0.0.1", 0), VerifyCounterHandler)
    cnt_port = cnt_srv.server_address[1]
    cnt_url = f"http://127.0.0.1:{cnt_port}"
    threading.Thread(target=cnt_srv.serve_forever, daemon=True).start()
    try:
        # Python helper: valid read followed by forged sig with same receipt must hit http-verify twice & refuse 401
        orig_service = py_site.SERVICE
        py_site.SERVICE = cnt_url
        try:
            a1, r1 = py_site.check_agent(
                "GET", "/a", "example.com",
                {"x-siwa-receipt": "same.receipt", "x-siwa-signature": "sig1=:valid:"},
                b"", key="siwa_sk_test", read_only=True,
            )
            assert a1 is not None and r1 is None, (a1, r1)
            a2, r2 = py_site.check_agent(
                "GET", "/b", "example.com",
                {"x-siwa-receipt": "same.receipt", "x-siwa-signature": "sig1=:forged:"},
                b"", key="siwa_sk_test", read_only=True,
            )
            assert a2 is None and r2 is not None and r2["status"] == 401, (a2, r2)
            assert verify_hits["count"] == 2, f"Python helper bypassed http-verify: hits={verify_hits['count']}"
        finally:
            py_site.SERVICE = orig_service

        # Node helper: same 8A check with readOnly: true
        node_8a = f"""
import {{ checkAgent }} from {json.dumps(JS_SITE)};
const req1 = new Request("http://example.com/a", {{
  method: "GET",
  headers: {{ "x-siwa-receipt": "same.receipt", "x-siwa-signature": "sig1=:valid:" }},
}});
const r1 = await checkAgent(req1, {{ key: "siwa_sk_test", readOnly: true }});
if (!r1.agent) throw new Error("expected agent on first read: " + JSON.stringify(r1));
const req2 = new Request("http://example.com/b", {{
  method: "GET",
  headers: {{ "x-siwa-receipt": "same.receipt", "x-siwa-signature": "sig1=:forged:" }},
}});
const r2 = await checkAgent(req2, {{ key: "siwa_sk_test", readOnly: true }});
if (!r2.refusal || r2.refusal.status !== 401) throw new Error("8A BYPASS! forged sig accepted: " + JSON.stringify(r2));
console.log("NODE_8A_OK");
"""
        out_8a = subprocess.check_output(
            [NODE_BIN, "--input-type=module", "-e", node_8a],
            env=dict(os.environ, SIWA_BROKER=cnt_url),
            text=True,
        )
        assert "NODE_8A_OK" in out_8a, out_8a
        assert verify_hits["count"] == 4, f"Node helper bypassed http-verify: hits={verify_hits['count']}"
    finally:
        cnt_srv.shutdown()
    print("   OK (Python & Node zero-dep helpers both refused forged signatures with readOnly=True)")
finally:
    mock_srv.shutdown()

print("ALL CLIENT & SITE HELPER CHECKS PASSED!")
