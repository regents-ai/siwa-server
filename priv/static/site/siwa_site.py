"""SIWA by Regents: a site's check, in one file with no dependencies (Python 3.11 or newer).

Run it as a practice site, with the site's test key in SIWA_SERVER_KEY:

    python3 siwa_site.py 4000

It answers every request at http://localhost:4000 with the agent that signed it.
In your own server, import `check_agent` and call it with the request's parts.
Guide: https://siwa.regents.sh/websites.md
"""

import base64
import collections
import contextlib
import hashlib
import http.client
import json
import logging
import os
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SERVICE = os.environ.get("SIWA_BROKER", "https://siwa.regents.sh")
DEFAULT_TIMEOUT_SECONDS = 10.0
MAX_LEASE_CACHE = 2000
MAX_LOCAL_REPLAYS = 10000
CLOCK_TOLERANCE_SECONDS = 120.0

# The headers an agent signs (plus optional x-siwa-hello-card). Only these go to SIWA;
# the request body never does.
SIGNED_HEADERS = (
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
)

log = logging.getLogger("siwa")

_lease_lock = threading.Lock()
_lease_cache: "collections.OrderedDict[str, tuple[dict, float]]" = collections.OrderedDict()
_local_replays: "collections.OrderedDict[str, float]" = collections.OrderedDict()


def clear_lease_cache():
    """Clears cached read-only leases and local replay entries."""
    with _lease_lock:
        _lease_cache.clear()
        _local_replays.clear()


def _sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _parse_iso_unix(raw: str) -> float | None:
    if not isinstance(raw, str) or not raw:
        return None
    try:
        dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.timestamp()
    except ValueError:
        return None


def _parse_timestamp_unix(raw: str | None) -> float | None:
    if not raw:
        return None
    if raw.isdigit():
        val = float(raw)
        return val / 1000.0 if val > 1e12 else val
    return _parse_iso_unix(raw)


def _try_read_lease(key: str | None, authority: str, headers: dict[str, str]):
    receipt = headers.get("x-siwa-receipt")
    signature = headers.get("x-siwa-signature")
    sig_input = headers.get("x-siwa-signature-input", "")
    if not key or not receipt or not signature:
        return None

    hello_card = headers.get("x-siwa-hello-card", "")
    cache_key = _sha256_hex(f"{key}\n{authority}\n{receipt}\n{hello_card}")
    now = time.time()

    with _lease_lock:
        entry = _lease_cache.get(cache_key)
        if entry is None:
            return None
        agent, expires_at = entry
        if now >= expires_at:
            _lease_cache.pop(cache_key, None)
            return None

        wallet = (headers.get("x-agent-wallet-address") or "").lower()
        try:
            chain_id = int(headers.get("x-agent-chain-id", ""))
        except ValueError:
            return None

        if wallet != agent.get("walletAddress") or chain_id != agent.get("chainId"):
            return None

        # Never downgrade a PQ-enrolled agent locally: require matching PQ key id & sig2.
        effective_policy = agent.get("effectivePolicy")
        if effective_policy and effective_policy != "ecc_only":
            if (
                headers.get("x-siwa-pq-key-id") != agent.get("pqKeyId")
                or "sig2=" not in sig_input
                or "sig2=" not in signature
            ):
                return None

        ts = _parse_timestamp_unix(headers.get("x-timestamp"))
        if ts is None or abs(now - ts) > CLOCK_TOLERANCE_SECONDS:
            return None

        sig_key = _sha256_hex(f"{cache_key}\n{signature}")
        seen_until = _local_replays.get(sig_key)
        if seen_until is not None and seen_until > now:
            return refused(401, "replayed_request", "This signed request has already been used.")

        if len(_local_replays) >= MAX_LOCAL_REPLAYS:
            expired_keys = [k for k, exp in _local_replays.items() if exp <= now]
            for k in expired_keys:
                _local_replays.pop(k, None)
            while len(_local_replays) >= MAX_LOCAL_REPLAYS:
                _local_replays.popitem(last=False)

        _local_replays[sig_key] = now + CLOCK_TOLERANCE_SECONDS
        _lease_cache.move_to_end(cache_key)
        return ({**agent, "leased": True}, None)


def _store_read_lease(key: str | None, authority: str, headers: dict[str, str], agent: dict):
    receipt = headers.get("x-siwa-receipt")
    signature = headers.get("x-siwa-signature")
    if not key or not receipt or not agent.get("leaseExpiresAt"):
        return

    expires_at = _parse_iso_unix(agent.get("leaseExpiresAt"))
    now = time.time()
    if expires_at is None or expires_at <= now:
        return

    hello_card = headers.get("x-siwa-hello-card", "")
    cache_key = _sha256_hex(f"{key}\n{authority}\n{receipt}\n{hello_card}")
    with _lease_lock:
        if cache_key not in _lease_cache and len(_lease_cache) >= MAX_LEASE_CACHE:
            _lease_cache.popitem(last=False)
        _lease_cache[cache_key] = (agent, expires_at)
        _lease_cache.move_to_end(cache_key)
        if signature:
            _local_replays[_sha256_hex(f"{cache_key}\n{signature}")] = now + CLOCK_TOLERANCE_SECONDS


def refused(status, code, message, retry_after=None):
    refusal = {"status": status, "code": code, "message": message, "retry_after": retry_after}
    return None, refusal


# Your site's own trouble (its key, proof, billing, cap or limits) and SIWA's. The
# agent learns only that it can try again; the reason stays in your log.
def unavailable(retry_after=None):
    message = "This site cannot check agent requests right now."
    return refused(503, "service_unavailable", message, retry_after)


def check_agent(
    method,
    path,
    host,
    headers,
    body=b"",
    *,
    key=None,
    read_only=False,
    timeout=DEFAULT_TIMEOUT_SECONDS,
):
    """Asks SIWA whether an agent signed this exact request for your site.

    Returns (agent, refusal): exactly one is None. `agent` is SIWA's answer about the
    agent; `refusal` is {"status", "code", "message", "retry_after"}, ready to send back
    as it is. Set `read_only=True` on GET/HEAD routes to enable local read-lease caching
    (including PQ-enrolled agents). Recommended production `timeout`: 1.5–2.5 seconds.
    """
    if key is None:
        key = os.environ.get("SIWA_SERVER_KEY")

    headers = {name.lower(): value for name, value in headers.items()}

    if "x-siwa-signature" not in headers:
        return refused(401, "signature_required", "This needs a signed agent request.")

    if not isinstance(host, str) or not host.strip():
        return refused(400, "bad_request", "Host header is required.")

    norm_method = method.upper()
    authority = host.strip().lower()
    can_lease = bool(read_only) and norm_method in ("GET", "HEAD") and not body

    if can_lease:
        leased = _try_read_lease(key, authority, headers)
        if leased is not None:
            return leased

    check = {
        "method": norm_method,
        "path": path,
        "authority": authority,
        "headers": {name: headers[name] for name in SIGNED_HEADERS if name in headers},
    }
    if can_lease:
        check["lease"] = True

    if body:
        digest = base64.b64encode(hashlib.sha256(body).digest()).decode()
        check["body_digest"] = f"sha-256=:{digest}:"

    request = urllib.request.Request(
        f"{SERVICE}/api/shared/siwa/http-verify",
        data=json.dumps(check).encode(),
        headers={"authorization": f"Bearer {key}", "content-type": "application/json"},
        method="POST",
    )

    # Never follow HTTP redirects while carrying the site's Bearer server key.
    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    opener = urllib.request.build_opener(_NoRedirect())

    # This waits for SIWA, so an async server runs check_agent with asyncio.to_thread.
    try:
        answer = opener.open(request, timeout=timeout)
    except urllib.error.HTTPError as refusal:
        answer = refusal  # urllib raises every answer but a 2xx; it is still SIWA's answer.
    except (OSError, http.client.HTTPException) as error:
        log.error("SIWA could not be reached: %s", error)
        return unavailable()

    try:
        said = json.loads(answer.read())
    except (OSError, http.client.HTTPException, ValueError):
        said = None

    if answer.status == 200 and said is not None:
        if can_lease:
            _store_read_lease(key, authority, headers, said["data"])
        return said["data"], None

    error = (said or {}).get("error") or {}
    code = error.get("code")

    # Per-site policy or denylist refusal is an agent-facing 403.
    if answer.status == 403 and code and (code == "agent_blocked" or code.startswith("site_policy_")):
        policy_refusal = {
            "status": 403,
            "code": code,
            "message": error.get("message"),
            "retry_after": None,
        }
        if error.get("hint"):
            policy_refusal["hint"] = error["hint"]
        return None, policy_refusal

    # A 401 or 409 whose code does not begin `site_` is about the agent's own request.
    if answer.status in (401, 409) and code and not code.startswith("site_"):
        agent_refusal = {
            "status": 401,
            "code": code,
            "message": error.get("message"),
            "retry_after": None,
        }
        if error.get("hint"):
            agent_refusal["hint"] = error["hint"]
        return None, agent_refusal

    log.error("SIWA refused this site's check: %s %s", answer.status, code)
    return unavailable(answer.headers.get("retry-after"))


class PracticeSite(BaseHTTPRequestHandler):
    """Run directly: a practice site that answers each request with the agent that signed
    it, and how many times that agent has called since the site started."""

    visits = {}
    visits_lock = threading.Lock()

    def answer(self):
        try:
            length = int(self.headers.get("content-length", 0))
            if length < 0:
                raise ValueError("negative content-length")
        except ValueError:
            self.send(400, {"error": {"code": "bad_request", "message": "Invalid Content-Length header."}})
            return

        body = self.rfile.read(length)
        host = self.headers.get("host")
        if not host or not host.strip():
            self.send(400, {"error": {"code": "bad_request", "message": "Host header is required."}})
            return

        agent, refusal = check_agent(self.command, self.path, host, self.headers, body)

        if refusal:
            error = {"code": refusal["code"], "message": refusal["message"]}
            self.send(refusal["status"], {"error": error}, refusal["retry_after"])
            return

        # `subject` is the caller ID: the same for this agent on every visit.
        with self.visits_lock:
            count = self.visits.get(agent["subject"], 0) + 1
            self.visits[agent["subject"]] = count

        self.send(
            200,
            {
                "caller": agent["subject"],
                "wallet": agent["walletAddress"],
                "visits": count,
                "effectivePolicy": agent.get("effectivePolicy"),
                "listing": agent["agentRegistration"],
                "person": agent["agentBook"],
                "helloCard": agent.get("helloCard"),
            },
        )

    # http.server answers a method with do_<METHOD>; these are all answered alike.
    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = answer

    def send(self, status, answer, retry_after=None):
        data = json.dumps(answer).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        if retry_after:
            self.send_header("retry-after", retry_after)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    # The site's log holds only what check_agent writes, not a line per request.
    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    port = sys.argv[1] if len(sys.argv) > 1 else ""

    if not os.environ.get("SIWA_SERVER_KEY") or not port.isdecimal():
        usage = "usage: SIWA_SERVER_KEY=<the site's test key> python3 siwa_site.py <port>"
        print(usage, file=sys.stderr)
        sys.exit(2)

    logging.basicConfig(format="%(message)s")

    # 127.0.0.1 is the address every computer has, and a client sent to localhost tries it.
    site = ThreadingHTTPServer(("127.0.0.1", int(port)), PracticeSite)
    print(f"practice site at http://localhost:{port}", flush=True)

    with contextlib.suppress(KeyboardInterrupt):
        site.serve_forever()
