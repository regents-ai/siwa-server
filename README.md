# siwa-server

[![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)](LICENSE)
[![Elixir 1.20.4](https://img.shields.io/badge/elixir-1.20.4-lightgrey)](https://elixir-lang.org)
[![Phoenix 1.8](https://img.shields.io/badge/phoenix-1.8-lightgrey)](https://www.phoenixframework.org)
[![PostgreSQL](https://img.shields.io/badge/postgres-required-lightgrey)](https://www.postgresql.org)

`siwa-server` is the Sign-In With Agent (SIWA) verification service run by Regents Labs on
Fly.io (`https://siwa.regents.sh`). It verifies possession-based cryptographic agent identity at
the HTTP request layer — proving which autonomous agent signed an exact host, method, path, and
body, and that the signed request has not been replayed — without requiring websites to issue
API keys or browser cookies to agents.

> [!TIP]
> **For Website, API & MCP Integrators:** You do **not** need to read the internal Regents
> deployment notes below to adopt SIWA.
> - **Overview, Quickstart & Pricing:** [regents.sh/siwa](https://regents.sh/siwa) · Console: [regents.sh/siwa/console](https://regents.sh/siwa/console)
> - **Website Integration Guide:** [`priv/static/websites.md`](priv/static/websites.md) (live at [siwa.regents.sh/websites.md](https://siwa.regents.sh/websites.md))
> - **Single-File Helpers (zero deps):** [`siwa-site.mjs`](priv/static/site/siwa-site.mjs) (+ [`siwa-site.d.mts`](priv/static/site/siwa-site.d.mts)) and [`siwa_site.py`](priv/static/site/siwa_site.py)
> - **Post-Quantum Specification (SIWA v3 ML-DSA-65):** [`priv/static/pq.md`](priv/static/pq.md) (live at [siwa.regents.sh/pq.md](https://siwa.regents.sh/pq.md) · [regents.sh/siwa/pq](https://regents.sh/siwa/pq))
> - **Security Model & Trust Boundaries:** [regents.sh/siwa/security](https://regents.sh/siwa/security)
> - **Live Demo:** [demo.regents.sh](https://demo.regents.sh) ([Elixir example](examples/phoenix))

> [!IMPORTANT]
> This service holds signing keys: each hosted connection's key, encrypted, in the sign-in
> database. Treat every deployment and every secret here as security-critical.

## Current production baseline (`siwa.regents.sh` `v115`–`v117`, Dec 2026)

- **Hardened production releases (`v115` `ebe900c` → `v117` `f2ed055`):** Runs two machines
  on Debian Trixie / OpenSSL 3.5.9 (non-root `USER nobody`) with `v115` fail-closed boundary
  hardening (duplicate `Authorization` / `x-siwa-audience` / forwarded header rejection,
  fail-closed `503` on DB faults in `HttpVerifier.verify_own/2`, `:siwa_pq_enroll` rate
  limiting, raw RPC/6PN error redaction, `"receipt"`/`"signature"` parameter filtering, and
  64 KiB client frame caps) plus `v116`–`v117` (`a424543`, `f2ed055`) dual-bucket ETS Edge
  `ScannerTarpit` (`6/60s` heavy malformed-UTF-8/recon probes and `90/60s` `400`/`401`/`404`
  bursts → instant `429` + `Retry-After` before `Plug.Parsers`/Router/DB, exported as
  `siwa_server_scanner_tarpit_blocked_total` to Fly Sentinel).
- **SIWA v2 / v3 hybrid post-quantum verification (`EIP-191` + FIPS 204 `ML-DSA-65`):**
  Built on `elixir-utils` `02a7a97` (`Siwa.PostQuantum`, `Siwa.AlgorithmPolicy`,
  `Siwa.ContractV3`, `Siwa.HybridRequestAuth`) with build-time ERTS `:mldsa65` assertion
  (`mldsa65_runtime_ok`), dual-PoP `ML-DSA-65` enrollment endpoints
  (`POST /api/shared/siwa/pq/enroll-challenge`, `POST /api/shared/siwa/pq/enroll`), hybrid
  request verification, and opt-in RFC 9881 AKP JWKS (`SIWA_CARD_PQ_KEYS`, fail-closed when
  configured without `:mldsa65`).
- **ERC-8004 + World AgentBook:** Supports optional Base ERC-8004 agent registry listing and
  linking (`0x8004A169FB4a3325136EB29fA0ceB6D2e539a432`) plus permanent World Chain AgentBook
  human vouching (`0xA23aB2712eA7BBa896930544C7d6636a96b944dA`).
- **Strict per-site audience & `@authority` isolation:** Unified
  [`https://regents.sh`](https://regents.sh) (`audience: regents`, serving flagship
  **[Techtree](https://regents.sh/techtree)** and **[Regents Cloak](https://regents.sh/cloak)**
  alongside Keyfleet, Autolaunch, and Patchbay) and `https://chainagent.ai`
  (`audience: chainagent`) are strictly isolated by both `x-siwa-audience` and signed
  `@authority`: a request or receipt minted for `regents.sh` is always refused at
  `chainagent.ai` and vice versa (`401 http_signature_invalid`).
- **Clients & CLI:** Verified alongside **`regents-cli 2.0.2`** (`regents`) and the served
  dependency-free helpers (`/agent/siwa_agent.py`, `/agent/siwa-agent.mjs`,
  `/site/siwa-site.mjs`, `/site/siwa_site.py`).

It owns:

- public SIWA sign-in routes under `/api/shared/siwa`
- protected request verification
- health and the served shared services contract, with metrics on a private port
- strict receipt, request-expiry, and replay checks for shared agent sign-in

It does not own product-specific app logic or Regent account registration. The platform calls
this service over HTTP rather than serving shared SIWA itself, and owns Regent staking routes
and client generation. Techtree proof and Fold policy stay in Techtree. SIWA only proves
request identity and audience when a product route needs a signed agent request.

This repository owns the shared services HTTP contract, at
`priv/static/regent-services-contract.openapiv3.yaml`. `mix siwa_server.contract_check` checks
it against this server's routes.

## Quickstart

You need the toolchain in `.tool-versions` (Erlang 29.1.2, Elixir 1.20.4, Node 26.12.0: the
Elixir and OTP the Dockerfile builds with; `mise` or `asdf` reads it) and a local
PostgreSQL 17. Copy `.env.example` to `.env.local` for local settings, then run `direnv allow`.

```bash
mix setup
make check
mix phx.server
```

`mix setup` fetches dependencies, then creates, migrates, and seeds the database.

> [!NOTE]
> Sign-in state lives in this service's own PostgreSQL database: nonces, receipts, and replay
> records (a hash of each used request, never its path). The [control API](#control-api)
> adds its customers, their sites, a hash of each site key, never the key, and each
> customer's billing periods with the agents counted in them (chain and address). It holds no
> other product data. What leaves the machine in production: the configured Base RPC endpoint, for on-chain
> checks.

## Where this sits

```text
  flagship client & product surfaces
    cloak (Regents Cloak)             macOS/Windows/Linux encrypted desktop agent client
    techtree                          skill uplift, benchmarks, verify & catalog on regents.sh
    ios                               Regents for iPhone mobile app & wallet signing
    regents-cli (2.0.2)               operator & agent CLI control surface
                    │
                    ▼
  web & API platforms (strictly isolated audiences)
    regents (regents-sh-web)          unified regents.sh platform (audience: regents)
    chainagent (chainagent-ai)        Chainagent research, signals & MCP platform (audience: chainagent)
                    │
                    ▼
  services and chain
    siwa-server                       SIWA v2/v3 (EIP-191 + ML-DSA-65) auth & replay   ◀ this repository
    media-web                         hosted card images and video
    fly-sentinel                      fleet security, monitoring & public /status
    regent-contracts                  canonical Solidity, ABIs, deployment records
    autolaunch-contracts              frozen Autolaunch V1 Solidity
```

## Public routes

| Route | Method | Purpose |
| --- | --- | --- |
| `/` | GET | Service root. |
| `/api/shared/siwa/audiences` | GET | The Regent sites agents can sign in to, one row per origin. The agent clients' `sites` command prints it. |
| `/api/shared/siwa/audience?origin=` | GET | The audience an agent signs in for at one exact origin. See [Audience lookup](#audience-lookup). |
| `/api/shared/siwa/hello-card` | POST | An agent's hello card from a Regent site it is paired on. See [Hello card](#hello-card). |
| `/.well-known/jwks.json` | GET | The public keys hello cards are signed with. |
| `/api/shared/siwa/workload-grant` | POST | An agent's Workload Authorization Grant for one outside authorization server. See [Workload grant](#workload-grant). |
| `/.well-known/workload-jwks.json` | GET | The public keys workload grants are signed with. |
| `/issuers/eip155/{chain}/{address}/.well-known/openid-configuration` | GET | One agent's workload issuer metadata. |
| `/site/siwa-site.mjs` | GET | The example check for a site, in one dependency-free Node file; `/websites.md` walks through it. |
| `/site/siwa-site.d.mts` | GET | TypeScript declarations for that file's `checkAgent`. |
| `/site/siwa_site.py` | GET | The same example check in one dependency-free Python file (3.11 or newer). |
| `/api/shared/siwa/wallet/nonce` | POST | Issue a wallet sign-in challenge. |
| `/api/shared/siwa/wallet/verify` | POST | Verify a wallet sign-in. |
| `/api/shared/siwa/http-verify` | POST | Verify a signed HTTP request (SIWA v2 `EIP-191` or v3 hybrid `EIP-191` + `ML-DSA-65`): a customer's site with its server key, a Regent site with its audience. |
| `/api/shared/siwa/pq/enroll-challenge` | POST | Issue a SIWA v3 dual-PoP FIPS 204 `ML-DSA-65` enrollment challenge. |
| `/api/shared/siwa/pq/enroll` | POST | Enroll a post-quantum `ML-DSA-65` credential after dual proof-of-possession verification. |
| `/api/shared/siwa/agent/register-step` | POST | Build the optional agent registry listing transaction. |
| `/api/shared/siwa/agent/registered` | POST | Read that transaction and keep the listing once it lands. |
| `/api/shared/siwa/agent/link-challenge` | POST | Check the registry names the wallet behind a listing made with another tool, and issue the message linking it. |
| `/api/shared/siwa/agent/link` | POST | Link that listing once the wallet has signed the message. |
| `/api/shared/siwa/agent-book/challenge` | POST | Read the person World's AgentBook names behind a wallet and issue the message accepting them. |
| `/api/shared/siwa/agent-book/accept` | POST | Keep that person once the wallet has signed the message. |
| `/agent-profiles/{profile_id}` | GET | A listed agent's public registration file. |
| `/healthz` | GET | Liveness. |
| `/readyz` | GET | Readiness, checked at most once every 30 seconds; requests in between get the last answer (`{"ready": true}` or `503` `{"ready": false}`). All internal checks (including `hosted_keys`, which opens one stored hosted connection key with `KEYSTORE_PASSWORD`) still run and log individual failures internally without exposing internal subsystem names publicly. |
| `/regent-services-contract.openapiv3.yaml` | GET | The served shared services contract. |
| `/api/control/v1/...` | GET, POST, PATCH, DELETE | The control API, for Regent sites acting for a signed-in person. See [Control API](#control-api). |

Sign-in has one path: the agent's wallet. A signed request binds the wallet, chain,
audience and the request body when it has one. A site checking a request sends
`body_digest`, the content-digest of the body it read, and never the body itself. A request
without a body needs no `body_digest`; no body and an empty body are the same request.
Protected request verification also expects the signed path to include the query string when
one is present. A customer's site asks with its server key; a Regent site named in
`SIWA_WALLET_ORIGINS` may still ask with only its audience in `x-siwa-audience`.

Malformed expiry values, expired requests, receipt-binding mismatches, and replayed requests
must fail closed.

**Server keys.** A customer's site (see [Control API](#control-api)) sends its server key
as the bearer:

```http
POST /api/shared/siwa/http-verify
Authorization: Bearer siwa_sk_live_...
content-type: application/json

{"method":"POST","path":"/v1/notes","authority":"acme.example","headers":{...},"body_digest":"sha-256=:...:"}
```

The key names the site, so `x-siwa-audience` may be left out; when it is sent it must be
the site's audience. A sandbox site always takes agents. A production site takes them only
once its `originProof.state` is `verified`. An archived site, or a revoked key, takes none. A
key that does not name a usable site is refused before the agent's request is looked at,
so the request is not used up and works afterwards with the right key. A customer's
site's audience sent without its key is refused.

A production site's request is used up and its agent counted in one database
transaction: the agent is counted once per customer in the customer's current billing
period, whichever of its production sites saw it first. While the period has a cap, a new
agent the cap has no room for is refused and the request is not used up; an agent already
counted this period always passes. A sandbox site's request is only used up, and counts
nothing. The answer adds the agent's `subject` (`eip155:<chain id>:<lowercase address>`)
and, for a production site, `usage`:

```json
{"subject":"eip155:8453:0xabc...","usage":{"activeThisPeriod":true,"newThisPeriod":true}}
```

An internal customer's billing period is the current UTC calendar month, opened by its
first counted agent. A paid customer's periods are opened for it; until one is running,
its production sites answer `402 billing_required`.

| Status | Code | When |
| --- | --- | --- |
| 401 | `site_key_invalid` | The key is unknown or revoked, or its site is archived. |
| 401 | `site_audience_mismatch` | `x-siwa-audience` is not the key's site's audience. |
| 401 | `site_key_required` | A customer's site's audience was sent without its key. |
| 402 | `billing_required` | The production site's customer has no billing period running now. The request is not used up. |
| 402 | `agent_cap_reached` | The period's cap has no room for another new agent. The request is not used up. |
| 403 | `site_not_verified` | The production site's origins are not proven yet. |
| 429 | `site_rate_limited` | The key's site has had 6,000 requests checked this minute. Refused before the request is checked, used up or its agent counted; `retry-after` says when to try again. |
| 503 | `verification_unavailable` | The database failed while the request was being used up and its agent counted, so neither happened. The site must not act on the request; the agent sends it again, signed fresh. |

Wallet sign-in, agent registration and AgentBook steps are limited per wallet address
the caller names, and every computer also has one ceiling across all of them (300 a
minute), so naming new addresses buys no more requests. `http-verify` is limited per
agent (600 a minute): its caller is a site's server, speaking for all of that site's agents,
so one computer's ceiling there is 3,000 a minute. A customer's site also has its own
ceiling of 6,000 a minute, however many of its servers ask with its keys.

**Example site.** [`examples/phoenix`](examples/phoenix) is a small Phoenix app, its own mix
project, that accepts agents with its server key through the shared `Siwa.AgentAuthPlug`; it
is also the demo at https://demo.regents.sh. It passes on a refusal of the agent's own
request as `401` with its code, and turns everything else, every refusal in the table above
included, into one `503 service_unavailable`, so an agent never learns the site's key,
billing or proof state; its log names the real reason. It stores nothing. This server's
checks and image leave it out.

### Audience lookup

An agent that is about to sign in for a site asks which audience the site's origin signs
in for. It sends one exact origin, the scheme and host as sites list them, with no path,
no trailing slash and the default port left out; it is compared in lower case. The answer
is a Regent site's audience from `SIWA_WALLET_ORIGINS`, or a customer's production site's
once its origins are proven and while it is not archived. Nothing is listed or searched:
an origin no site lists, a sandbox site's, and one whose site is unproven or archived all
answer the same 404. A sandbox site lists `http://localhost` origins that every developer's
own computer shares, so none of them names one site. Lookups are limited to 600 a minute
per calling computer.

```http
GET /api/shared/siwa/audience?origin=https%3A%2F%2Facme.example
200 {"code":"audience","data":{"audience":"acme","origin":"https://acme.example"}}

GET /api/shared/siwa/audience?origin=https%3A%2F%2Funknown.example
404 {"error":{"code":"audience_not_found","message":"no site accepts agent sign-in at this origin","hint":"..."}}

GET /api/shared/siwa/audience?origin=https%3A%2F%2Facme.example&audience=acme
400 {"error":{"code":"invalid_request","message":"the query must hold one origin and nothing else","hint":"..."}}
```

Both agent clients ask here to find a site's audience; their `sites` command still prints
the Regent sites from `/api/shared/siwa/audiences`. An agent reaches a sandbox site, which
is never found here, at its `http://localhost:<port>` address by the site's audience, its
handle: `request METHOD http://localhost:<port>/<path> --handle HANDLE` (and `headers` the
same way) signs in for HANDLE without asking here, and the clients refuse `--handle` with
any other address. The site checks those requests with its test key (`siwa_sk_test_...`),
and they are never counted or billed.

## Hello card

A hello card is this server's signed note that a Regent site said an agent is paired with a
person there. The agent keeps it for a day and shows it to other sites, which check it
against this server's published keys without asking anyone.

**Getting one.** The agent sends a signed request to this server, with its host as the
authority and the sign-in receipt for the site it is paired on. The body is exactly one
field, that site's audience from `SIWA_WALLET_ORIGINS`:

```http
POST /api/shared/siwa/hello-card
content-type: application/json

{"pairedOn":"keyfleet"}
```

The request is checked here the way `http-verify` checks one for a site, and used up once.
This server then asks the site, at its first origin, whether the agent is paired there:

```http
POST https://keyfleet.ai/api/agents/v1/pairing
authorization: Bearer <service token>
content-type: application/json

{"subject":"eip155:8453:0xabc..."}
```

The service token is a compact JWS signed with this server's card key, header
`{"alg":"EdDSA","typ":"siwa-service+jwt","kid":"..."}`, with the claims `iss` (this server's
URL), `aud` (the site's origin), `sub` (the agent's subject), `iat`, `exp` (60 seconds later)
and `jti`. The site checks it against the published keys before it answers:

- `200 {"name":"Astra","person":"8c1f2e7a-3b4d-4f60-9a12-5de7c0b8a941","pairedAt":"2026-11-01T09:30:00Z"}`,
  exactly those three, when the agent is paired with a person there: `name` is the agent's
  name and `person` is the person's profile code, the random id of their Regent profile and
  never a name, 1 to 200 characters each, and `pairedAt` is in UTC;
- `404` when it is not;
- `409 {"code":"person_has_no_profile"}` when the agent is paired with a person who has no
  profile there yet, which the site makes only once that person signs in there with a
  wallet. Any other field beside `code` is ignored.

The site is asked once, with 5 seconds to connect and 5 to answer, and a redirect is not
followed. The answer:

```json
{"code":"hello_card","data":{"card":"eyJ...","cardId":"...","subject":"eip155:8453:0xabc...","name":"Astra","person":"8c1f2e7a-3b4d-4f60-9a12-5de7c0b8a941","pairedAt":"2026-11-01T09:30:00Z","pairedOn":"keyfleet","issuedAt":"2026-11-17T12:00:00Z","expiresAt":"2026-11-18T12:00:00Z"}}
```

`card` is a compact JWS, header `{"alg":"EdDSA","typ":"siwa-hello-card+jws","kid":"..."}`,
whose payload is exactly the other eight fields. `cardId` is 16 random bytes in unpadded
base64url, and every time is ISO 8601 UTC in whole seconds. Nothing is stored; the log has
each card's id, site and subject, never the card or the person. Cards are limited to 60 a
minute per calling computer.

| Status | Code | When |
| --- | --- | --- |
| 400 | `invalid_request` | The body is not exactly `{"pairedOn": "<site>"}`. |
| 401 | `http_signature_invalid`, `receipt_binding_mismatch`, ... | The signed request does not check out, as `http-verify` would say: for example it was addressed to another host, or its receipt is for another site than `pairedOn`. |
| 404 | `hello_card_site_unknown` | `pairedOn` is not a Regent site in `SIWA_WALLET_ORIGINS`. |
| 404 | `hello_card_not_paired` | The site says the agent is not paired there. |
| 409 | `request_replayed` | The signed request was already used. |
| 409 | `hello_card_person_has_no_profile` | The site says the agent is paired with a person who has no profile there yet. No card is made; the agent asks again once that person has signed in on that site with a wallet. |
| 429 | `rate_limited` | Over 60 a minute from one computer; `retry-after` says when to try again. |
| 502 | `hello_card_site_unavailable` | The site gave any other answer, a redirect, or none in time. The log has the site and the reason, never the token. Nothing is retried; the agent asks again. |
| 503 | `hello_card_not_configured` | `SIWA_CARD_KEYS` is not set on this server. |

**Keys.** `GET /.well-known/jwks.json` lists each key in `SIWA_CARD_KEYS` as a public Ed25519
JWK (`kty` `OKP`, `crv` `Ed25519`, `alg` `EdDSA`, `use` `sig`, `kid`, `x`), the signing key
first, and may be cached for an hour. `kid` is the key's RFC 7638 thumbprint. While no key is
set, the list is empty. To change keys, add the new one second, wait an hour, swap them so it
signs, and drop the old one a day and an hour later, when the last card it signed has
expired.

**Checking a card.** An agent shows its card in the `x-siwa-hello-card` header beside a
signed request. The signature does not cover that header, so a site checks four things:

1. The signed request, as for any agent (`http-verify` or `Siwa.AgentAuthPlug`), which gives
   its subject.
2. The card's signature, with the published key its `kid` names; `alg` is `EdDSA` and `typ`
   is `siwa-hello-card+jws`.
3. The card's payload: exactly its eight fields, and `expiresAt` still ahead.
4. The card's `subject` is the signed request's subject. Otherwise the card is another
   agent's and says nothing about this one.

A card that passes says only that, until it expires, the site `pairedOn` had this agent
paired with the person whose profile code is `person`. The code is random and says nothing
else about them. A site must not conclude from it:

- that the agent is paired here, on the site reading it;
- that the person approved this request, or anything the agent does here;
- that `name` is unique or verified: it is what the agent is called on that site;
- that `person` is signed in here, or is anyone in particular here;
- that the agent or its person can pay;
- that the agent is honest or capable;
- anything at all once the card has expired, or when the request beside it is not signed by
  the card's `subject`.

Page copy says "paired with a person on <site>", never "trusted" or "verified". `person` is
a code, not a name: a page never greets anyone with it.

Both agent clients get and show cards: `hello-card SITE` asks for one from the site it is
paired on and keeps it in `<home>/cards/<audience>.json`, and `request ... --hello-card SITE`
sends the kept card from that site. With no card kept, or an expired one, the client refuses
and sends nothing; it never gets a card on its own.

## Workload grant

A workload grant is a short signed pass this server gives an agent for one outside service: a
Workload Authorization Grant
([draft-carleton-workload-authz-grant-02](https://www.ietf.org/archive/id/draft-carleton-workload-authz-grant-02.txt)).
The agent sends it to that service's authorization server as an RFC 7523 JWT bearer grant,
and the authorization server checks it against this server's published keys and gives the
agent an access token. Nothing is stored here.

**One issuer per agent.** Each agent is its own issuer,
`<this server's URL>/issuers/eip155/<chain id>/<address in lowercase hex>`, for example
`https://siwa.regents.sh/issuers/eip155/8453/0xabc...`. An authorization server that registers
an issuer trusts exactly one agent, whatever `aud_tenant` that agent puts in its grants.

**Getting one.** The agent sends a signed request to this server, with its host as the
authority and the sign-in receipt it holds for any Regent site in `SIWA_WALLET_ORIGINS`:

```http
POST /api/shared/siwa/workload-grant
content-type: application/json

{"audience":"https://auth.example.com","audTenant":"acme-prod","scope":"tickets:read"}
```

`audience` is the authorization server's issuer: an `https://` URL with a host and no fragment,
at most 255 bytes, copied into the grant as sent. `audTenant` (1 to 255 bytes) and `scope`
(1 to 1000 bytes of RFC 6749 scope tokens separated by single spaces) are optional. No other
field is accepted. The request is checked the way a hello card request is, and used up once.
The answer, sent with `cache-control: no-store`:

```json
{"code":"workload_grant","data":{"grant":"eyJ...","issuer":"https://siwa.regents.sh/issuers/eip155/8453/0xabc...","subject":"eip155:8453:0xabc...","audience":"https://auth.example.com","expiresAt":"2026-12-11T12:01:00Z"}}
```

`grant` is a compact JWS, header exactly `{"alg":"ES256","typ":"oauth-wag+jwt","kid":"..."}`,
with the claims `iss` (the agent's issuer), `sub` (the agent's subject), `aud` (the audience),
`iat`, `nbf` (15 seconds earlier, for receivers whose clock runs behind), `exp` (60 seconds after `iat`), `jti` (16 random bytes, unpadded base64url),
and `scope` and `aud_tenant` only when asked for. `iss` and `sub` always come from the signed
request, never from the body. The log has each grant's `jti`, the audience's host and the
subject, never the grant or the tenant value. Grants are limited to 60 a minute per calling
computer.

| Status | Code | When |
| --- | --- | --- |
| 400 | `invalid_request` | The body is not exactly `audience` with optional `audTenant` and `scope`, or a value breaks its rule. |
| 401 | `http_headers_missing`, `http_signature_invalid`, `receipt_invalid`, ... | The signed request does not check out, as `http-verify` would say: for example it is unsigned or was addressed to another host. |
| 409 | `request_replayed` | The signed request was already used. |
| 429 | `rate_limited` | Over 60 a minute from one computer; `retry-after` says when to try again. |
| 503 | `workload_grant_not_configured` | `SIWA_GRANT_KEYS` is not set on this server. |

**Keys and metadata.** Both are plain GETs, with no sign-in, and may be cached for five
minutes:

- `GET /.well-known/workload-jwks.json` lists each key in `SIWA_GRANT_KEYS` as a public P-256
  JWK (`kty` `EC`, `crv` `P-256`, `x`, `y`, `use` `sig`, `alg` `ES256`, `kid`), the signing key
  first. `kid` is the key's RFC 7638 thumbprint. While no key is set, the list is empty.
  Hello card keys stay at `/.well-known/jwks.json`, unchanged.
- `GET <issuer>/.well-known/openid-configuration` answers exactly `issuer`, the same string as
  that agent's grants' `iss`, and `jwks_uri`, the key set above. It answers for any
  well-formed agent address, reading nothing; a chain id that is not a positive decimal
  number or an address that is not lowercase `0x` and 40 hex characters answers
  `404 workload_issuer_not_found`.

To change keys, add the new one second, wait five minutes, swap them so it signs, and drop the
old one five minutes after that, when every receiver has read the new set and the last grant
the old key signed has expired.

## Control API

The paid sign-in product's customers manage their account here: a customer, its cap and
usage, the agents counted this billing period, its sites, each site's server keys, and its
subscription and invoices (see [Billing](#billing)).
Regent sites (the template first, then regents.sh, Patchbay and Chainagent) call it from
their own server for the person signed in to them with Privy. A site's server key is what
the site sends to `http-verify` (see [Server keys](#public-routes)); a usable site's
audience is also one agents sign in for, from the site's own origins.

It is off until `PRIVY_APP_ID` and `PRIVY_VERIFICATION_KEY` are both set: every route then
answers `503 control_not_configured`, and the rest of the service runs as before.

**Signing in.** The site trades the person's Privy sign-in for a control token, which lasts
15 minutes and names only the person's Privy DID. Every other route takes that token as the
bearer, and reaches only that person's customer. A site, key or customer that is not theirs
answers exactly as one that does not exist. Exchanges are limited to 600 a minute per
calling computer, which is the site's server for all its people: about 450 people signed in
to one site at once.

```http
POST /api/control/v1/session
Authorization: Bearer <Privy access token>
privy-id-token: <Privy identity token>

200 {"code":"control_session","data":{"token":"SFMyNTY...","expiresAt":"2026-11-14T07:11:57Z","did":"did:privy:cmabc123"}}
```

Both Privy tokens must be current, for this server's Privy app, from the same sign-in.

**Rules.** A person has at most one customer. A site's `audience` is what its agents sign
in for: 1 to 64 lowercase letters, digits, `-` or `_`, starting with a letter or digit,
never one used by any other site (archived ones too) or listed in `SIWA_WALLET_ORIGINS`. A
`sandbox` site lists only `http://localhost:<port>` origins and needs no proof it owns them;
a `production` site lists only `https://` origins with a lowercase host and nothing after
it, and its `originProof.state` is `unverified` when made and again whenever its origins
change (see Origin proof below); a sandbox site's `originProof` is null.
A site lists 1 to 10 origins, none twice. Names are 1 to 100 characters. A site's audience
and environment never change. Archiving a site keeps it, hides it, keeps its audience taken,
and stops its keys. A server key (`siwa_sk_test_...` for sandbox, `siwa_sk_live_...` for
production) is shown once, when made; the server keeps only its SHA-256 hash and its first
19 characters. A site has at most 5 keys that are not revoked. A body may hold only the
fields its route names, and a query only the parameters its route names.

**Price and cap (Price v2).** A billing period's base fee is `$0.00` for up to 500 unique
active agents per company per month (with a Stripe payment method on file), then `$0.049`
(4.9 cents) for each unique active agent after, worked out in tenths of a cent so it stays
exact: `feeCents` is a string with one decimal place, such as `"0.0"` or `"2450.0"`.
`capCents` is the most the customer pays in one period, or null for no cap; it is at least
`0` (setting `0` caps strictly at the 500 free active agents) and is set on the customer and
its current period together, and never below the fee that period has already reached.
`maxAgents` is the most agents the cap pays for (`500 + (capCents × 10) ÷ 49`, rounded
down). A new period takes the customer's cap when it opens.

**Origin proof.** A production site takes agents only once its company has proven every
one of its origins is its own. Each site has a token, made when the site is made, that
never changes and is not a secret. The company publishes it as the whole of a file at
`https://<origin>/.well-known/siwa-site.txt` for each origin (`originProof.fileUrls`), then
asks for a check with `POST /sites/{id}/proof`. The check reads every origin's file at
once and compares it with the token, surrounding whitespace ignored. When every origin
serves it, the site becomes `verified`, with `verifiedAt`, and stays verified until its
origins change. Otherwise `checkedAt` is set, `failedOrigin` and `failureReason` name the
first of the site's origins that failed and why, and the site stays `unverified`. A
verified site is answered as it is, with nothing read; a sandbox site answers
`409 site_proof_not_needed`. A site may be checked 10 times a minute.

Each read is made safe wherever the origin points: https on the default port only; every
address the host resolves to, IPv4 and IPv6, must be public (loopback, private,
link-local, unique-local, shared CGNAT, multicast, unspecified and IPv4-mapped addresses
are refused); the connection goes to the address that was checked, so the name is never
resolved twice; a redirect is never followed; nothing is retried; and the read stops after
5 seconds or 1 KB.

| `failureReason` | When |
| --- | --- |
| `not_https` | The origin is not https on the default port. |
| `address_not_allowed` | The host resolves to an address that is not public. |
| `unreachable` | The host has no address, or could not be reached or read within 5 seconds. |
| `redirected` | The file answered with a redirect. |
| `not_found` | The file answered with a status other than 200. |
| `too_large` | The file is over 1 KB. |
| `wrong_token` | The file does not hold the site's token. |

| Agents | Fee (cents) | Cap (cents) | Most agents |
| --- | --- | --- | --- |
| 0 to 500 | 0.0 | 0 | 500 |
| 501 | 4.9 | 5 | 501 |
| 1,000 | 2450.0 | 2450 | 1,000 |
| 2,500 | 9800.0 | 9800 | 2,500 |
| 10,000 | 46550.0 | 46550 | 10,000 |

| Route | Body | Success |
| --- | --- | --- |
| `POST /session` | none (headers above) | `200 control_session` |
| `GET /account` | none | `200 account`, with `usage` this period or null, and `billing` |
| `POST /customer` | `name` | `201 customer_created` |
| `PATCH /customer` | `name` | `200 customer_updated` |
| `PUT /cap` | `capCents`, a whole number of cents or null | `200 cap_updated`, the customer and `usage` |
| `GET /agents?after=&limit=` | none | `200 agents`, this period's agents newest first, `limit` 1 to 200 (50 when left out), and `next` for `after` |
| `GET /sites` | none | `200 sites`, oldest first |
| `GET /sites/{id}` | none | `200 site` |
| `POST /sites` | `name`, `audience`, `environment`, `origins` | `201 site_created` |
| `PATCH /sites/{id}` | `name` and/or `origins` | `200 site_updated` |
| `DELETE /sites/{id}` | none | `200 site_archived` |
| `POST /sites/{id}/proof` | none | `200 site_proof_checked`, the site after the check |
| `GET /sites/{id}/keys` | none | `200 site_keys`, newest first, revoked ones too |
| `POST /sites/{id}/keys` | none | `201 site_key_created`, the only answer holding `key` |
| `DELETE /sites/{id}/keys/{key_id}` | none | `200 site_key_revoked`; again changes nothing |
| `POST /billing/checkout` | `returnUrl` | `200 billing_checkout`, the Stripe Checkout page's `url` |
| `POST /billing/portal` | `returnUrl` | `200 billing_portal`, the Stripe billing page's `url` |
| `GET /billing/invoices?after=&limit=` | none | `200 invoices`, read from Stripe newest first, `limit` 1 to 50 (12 when left out), and `next` for `after` |

Every path is under `/api/control/v1`. Examples, each with `Authorization: Bearer <control token>`:

```http
GET /api/control/v1/account
200 {"code":"account","data":{"did":"did:privy:cmabc123","customer":null,"usage":null,"billing":{"configured":true,"subscriptionStatus":null}}}

POST /api/control/v1/customer   {"name":"Acme"}
201 {"code":"customer_created","data":{"id":"551352af-783e-4b8e-b409-24b8555683d7","name":"Acme","kind":"paid","capCents":null,"createdAt":"2026-11-14T06:56:57Z","updatedAt":"2026-11-14T06:56:57Z"}}

PATCH /api/control/v1/customer   {"name":"Acme Labs"}
200 {"code":"customer_updated","data":{"id":"551352af-...","name":"Acme Labs","kind":"paid","capCents":null,"createdAt":"...","updatedAt":"..."}}

PUT /api/control/v1/cap   {"capCents":2450}
200 {"code":"cap_updated","data":{"customer":{"id":"551352af-...","capCents":2450, ...},"usage":{"periodStartsAt":"2026-11-01T00:00:00Z","periodEndsAt":"2026-12-01T00:00:00Z","activeAgents":2,"includedAgents":500,"feeCents":"0.0","capCents":2450,"maxAgents":1000}}}

GET /api/control/v1/agents?limit=2
200 {"code":"agents","data":{"agents":[{"subject":"eip155:8453:0x5f...","firstVerifiedAt":"2026-11-14T06:58:02.114071Z","firstSiteId":"204cdfd8-..."},{"subject":"eip155:8453:0x1c...","firstVerifiedAt":"2026-11-14T06:57:40.552310Z","firstSiteId":"204cdfd8-..."}],"next":"MTc2MzEwMzQ2MDU1MjMxMC4..."}}

POST /api/control/v1/sites   {"name":"Acme","audience":"acme","environment":"production","origins":["https://acme.example"]}
201 {"code":"site_created","data":{"id":"204cdfd8-3ba2-44f5-b235-268addb0e013","name":"Acme","audience":"acme","environment":"production","origins":["https://acme.example"],"originProof":{"state":"unverified","token":"siwa_site_3f6c1d0e9a8b4c2d8e7f6a5b4c3d2e1f","fileUrls":["https://acme.example/.well-known/siwa-site.txt"],"checkedAt":null,"verifiedAt":null,"failureReason":null,"failedOrigin":null},"archivedAt":null,"createdAt":"2026-11-14T06:56:57Z","updatedAt":"2026-11-14T06:56:57Z"}}

GET /api/control/v1/sites
200 {"code":"sites","data":{"sites":[{"id":"204cdfd8-...","name":"Acme","audience":"acme", ...}]}}

GET /api/control/v1/sites/204cdfd8-3ba2-44f5-b235-268addb0e013
200 {"code":"site","data":{"id":"204cdfd8-...", ...}}

PATCH /api/control/v1/sites/204cdfd8-...   {"name":"Acme Web","origins":["https://www.acme.example"]}
200 {"code":"site_updated","data":{"id":"204cdfd8-...","name":"Acme Web","origins":["https://www.acme.example"],"originProof":{"state":"unverified","token":"siwa_site_3f6c...","fileUrls":["https://www.acme.example/.well-known/siwa-site.txt"],"checkedAt":null,"verifiedAt":null,"failureReason":null,"failedOrigin":null}, ...}}

POST /api/control/v1/sites/204cdfd8-.../proof
200 {"code":"site_proof_checked","data":{"id":"204cdfd8-...","originProof":{"state":"unverified","token":"siwa_site_3f6c...","fileUrls":["https://www.acme.example/.well-known/siwa-site.txt"],"checkedAt":"2026-11-14T07:02:10Z","verifiedAt":null,"failureReason":"wrong_token","failedOrigin":"https://www.acme.example"}, ...}}

POST /api/control/v1/sites/204cdfd8-.../proof
200 {"code":"site_proof_checked","data":{"id":"204cdfd8-...","originProof":{"state":"verified","token":"siwa_site_3f6c...","fileUrls":["https://www.acme.example/.well-known/siwa-site.txt"],"checkedAt":"2026-11-14T07:04:31Z","verifiedAt":"2026-11-14T07:04:31Z","failureReason":null,"failedOrigin":null}, ...}}

DELETE /api/control/v1/sites/204cdfd8-...
200 {"code":"site_archived","data":{"id":"204cdfd8-...","archivedAt":"2026-11-14T06:56:57Z", ...}}

POST /api/control/v1/sites/204cdfd8-.../keys
201 {"code":"site_key_created","data":{"id":"f5abb4c6-284c-4708-86e4-2476f6d1e890","prefix":"siwa_sk_live_QssKxd","key":"siwa_sk_live_QssKxd...","createdAt":"2026-11-14T06:56:57Z","revokedAt":null}}

GET /api/control/v1/sites/204cdfd8-.../keys
200 {"code":"site_keys","data":{"keys":[{"id":"f5abb4c6-...","prefix":"siwa_sk_live_QssKxd","createdAt":"2026-11-14T06:56:57Z","revokedAt":null}]}}

DELETE /api/control/v1/sites/204cdfd8-.../keys/f5abb4c6-...
200 {"code":"site_key_revoked","data":{"id":"f5abb4c6-...","prefix":"siwa_sk_live_QssKxd","createdAt":"2026-11-14T06:56:57Z","revokedAt":"2026-11-14T06:56:57Z"}}

POST /api/control/v1/billing/checkout   {"returnUrl":"https://regents.sh/billing"}
200 {"code":"billing_checkout","data":{"url":"https://checkout.stripe.com/c/pay/cs_test_a1..."}}

POST /api/control/v1/billing/portal   {"returnUrl":"https://regents.sh/billing"}
200 {"code":"billing_portal","data":{"url":"https://billing.stripe.com/p/session/test_YWNj..."}}

GET /api/control/v1/billing/invoices?limit=1
200 {"code":"invoices","data":{"invoices":[{"id":"in_1Q...","createdAt":"2026-12-01T09:31:02Z","periodStartsAt":"2026-11-01T09:30:00Z","periodEndsAt":"2026-12-01T09:30:00Z","totalCents":24750,"status":"paid","hostedUrl":"https://invoice.stripe.com/i/acct_.../test_YW...","agents":2500}],"next":"in_1Q..."}}
```

A refusal is `{"error":{"code","message","hint"}}`; a field refusal adds `fields`, each
field's reasons:

```http
422 {"error":{"code":"control_fields_invalid","message":"some fields are not valid","hint":"...","fields":{"audience":["has already been taken"]}}}
```

| Status | Code | When |
| --- | --- | --- |
| 400 | `control_request_invalid` | The body holds a field the route does not take, such as `audience` on `PATCH /sites/{id}`, or the query a parameter it does not take. |
| 401 | `privy_proof_invalid` | `POST /session`: the Privy tokens are missing, expired, for another app, from two sign-ins, or not signed by Privy. |
| 401 | `control_token_invalid` | The control token is missing, not valid or older than 15 minutes. |
| 404 | `customer_not_found` | The person has no customer yet (`PATCH /customer`, `PUT /cap`, `GET /agents`, every site route and every billing route). |
| 404 | `site_not_found` | No site with that id among the person's sites that are not archived. |
| 404 | `site_key_not_found` | No key with that id on that site. |
| 409 | `customer_exists` | `POST /customer` when the person already has one. |
| 409 | `site_key_limit` | The site already has 5 keys that are not revoked. |
| 409 | `site_proof_not_needed` | `POST /sites/{id}/proof` on a sandbox site, which needs no proof. |
| 409 | `subscription_exists` | `POST /billing/checkout` while the customer's subscription is `active`, `trialing` or `past_due`. |
| 409 | `billing_not_needed` | `POST /billing/checkout` for an internal customer, which is not billed. |
| 409 | `billing_not_started` | `POST /billing/portal` before the customer's first checkout. |
| 422 | `control_fields_invalid` | A field broke its rule; `fields` says which and why. On `PUT /cap`, a cap below 0 or below the fee this period has already reached; on `GET /agents`, a `limit` outside 1 to 200 or an `after` this list did not give; on `GET /billing/invoices`, a `limit` outside 1 to 50 or an `after` that is not an invoice id; on the billing pages, a `returnUrl` that is not https on one of `SIWA_PORTAL_ORIGINS`. |
| 429 | `rate_limited` | `POST /session` more than 600 times a minute from one computer, `POST /sites/{id}/proof` more than 10 times a minute for one site, or `GET /billing/invoices` more than 30 times a minute for one customer; `retry-after` says when to try again. |
| 502 | `billing_provider_failed` | A billing route: Stripe did not answer as expected. Nothing changed here. |
| 503 | `control_not_configured` | The Privy settings are not set on this server. |
| 503 | `billing_not_configured` | A billing route: the Stripe settings are not all set on this server. |

## Billing

A paid customer's production sites take agents only while its Stripe subscription is
`active`, `trialing` or `past_due`; otherwise `http-verify` answers `402 billing_required`.
Internal customers are not billed and count by calendar month as before.

**Subscribing.** The site sends its person to `POST /billing/checkout`'s page. The first
call makes the customer's Stripe customer, named with the customer's name, with its SIWA id
in its metadata and no email, and every later call uses it. The page subscribes it to the
SIWA Price v2 plan: `$0.00` a month for up to 500 unique active agents, then 4.9 cents
(`$0.049`) for each unique active agent after. `POST /billing/portal` opens Stripe's billing page for it. Both send the person back
to `returnUrl`, which must be https on one of `SIWA_PORTAL_ORIGINS` exactly.

**Periods.** Each billing period is the subscription's current period as Stripe gives it.
When a period ends before Stripe's notice of the next one arrives, the first agent counted
opens the next period at the exact end of the last one, a calendar month long, and Stripe's
period replaces that end when its notice arrives.

**Counting to Stripe.** Every 5 minutes, each paid period whose count rose since it was
last sent sends its whole agent count to Stripe's meter (`siwa_active_agents`, which keeps
the last value). A minute after the period ends the final count is sent, then the meter is
read back and compared with the count here. Stripe bills by the minute, so counts are sent
for the period's last whole minute at the latest.

**Checks.** If the meter still disagrees after 10 minutes, the period is marked, the log
says `billing check failed check=meter`, and its invoice is held as a draft
(`auto_advance` off) for someone to look at. When the invoice is finalised, the agents and
total it bills are compared with the count and the price; a difference is logged as
`billing check failed check=invoice`. A second running subscription for one customer is
logged as `check=subscription` and not taken in. Each one also counts in
`siwa_server_billing_check_failures_total`, by `check`. Nothing here ever changes a count.

**Setting it up.** Run the setup task once for each Stripe account; it finds or makes the
meter, product and price, changes nothing when run again, and prints the two settings:

```bash
mix siwa_server.stripe_setup
```

Then add a webhook endpoint in Stripe for `https://<host>/api/stripe/webhook` sending
`checkout.session.completed`, `customer.subscription.created`,
`customer.subscription.updated`, `customer.subscription.deleted`, `invoice.created` and
`invoice.finalized`, and set its signing secret as `STRIPE_WEBHOOK_SECRET`. The endpoint
takes only notices its `Stripe-Signature` signs, at most 5 minutes old; each is kept once by
its id, and what it says is read from Stripe again before it is acted on.

Billing is off until all five of `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`,
`STRIPE_PRICE_ID`, `STRIPE_METER_EVENT_NAME` and `SIWA_PORTAL_ORIGINS` are set; every billing
route and the webhook then answer `503 billing_not_configured`, and the account says
`"configured": false`. `STRIPE_SECRET_KEY` and `STRIPE_WEBHOOK_SECRET` are secrets: set them
with `fly secrets set`, never in `fly.toml`.

## Required configuration

| Variable | Required | What it is for |
| --- | --- | --- |
| `DATABASE_URL` | Yes in production | PostgreSQL connection string for the sign-in state. |
| `MIGRATION_DATABASE_URL` | Yes for the release command | PostgreSQL connection string the release command (`SIWA_RELEASE_COMMAND=migrate`) runs migrations with. |
| `SECRET_KEY_BASE` | Yes in production | Endpoint signing secret. |
| `PHX_HOST` | Yes in production | Public hostname the endpoint builds URLs from. |
| `SIWA_RECEIPT_SECRET` | Yes in production | Secret that binds and validates receipts. |
| `KEYSTORE_PASSWORD` | Yes in production | Password the hosted connections' keys are encrypted with. |
| `BASE_RPC_URL` | Yes in production | Base mainnet JSON-RPC endpoint. |
| `ETHEREUM_RPC_URL` | Yes in production | Ethereum mainnet JSON-RPC endpoint, for smart wallets that sign in on Ethereum. |
| `WORLD_RPC_URL` | Yes in production | World Chain JSON-RPC endpoint, for reading World's AgentBook. |

## Optional configuration

| Variable | Default | What it is for |
| --- | --- | --- |
| `PHX_SERVER` | unset | `true` starts the HTTP server in a release. |
| `PORT` | `4000` | HTTP port. The Fly deployment uses `8080`. |
| `ECTO_IPV6` | unset | `true` connects to PostgreSQL over IPv6. |
| `DNS_CLUSTER_QUERY` | unset | DNS query used for clustering. |
| `SIWA_NONCE_TTL_SECONDS` | `300` | How long an issued nonce stays valid. |
| `SIWA_RECEIPT_TTL_SECONDS` | `3600` | How long a receipt stays valid. |
| `SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS` | `300` | Clock skew allowed on a signed HTTP request, and the longest one may last. At least `120`, the contract's signing lifetime. |
| `SIWA_HOSTED_SIGNERS` | unset | Each site's own key for hosted signing (Patchbay's ChatGPT app, Keyfleet's Claude connector and ChatGPT app, the template's and Chainagent's Claude connectors), as `site=key` pairs. Unset lets no site sign. |
| `SIWA_WALLET_ORIGINS` | unset | Approved `audience=origin` pairs for wallet sign-in, comma separated; an audience may repeat with more origins. Unset disables it. |
| `SIWA_CARD_KEYS` | unset | Secret. One or two Ed25519 keys for [hello cards](#hello-card), comma separated, each 32 random bytes as unpadded base64url, for example `fly secrets set SIWA_CARD_KEYS="$(elixir -e 'IO.write(Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false))')"`. The first signs; both are published. Unset turns hello cards off. |
| `SIWA_GRANT_KEYS` | unset | Secret. One or two P-256 private keys for [workload grants](#workload-grant), comma separated, each the 32-byte scalar as unpadded base64url, for example `elixir -e '{_, k} = :crypto.generate_key(:ecdh, :secp256r1); IO.puts("SIWA_GRANT_KEYS=" <> Base.url_encode64(<<:binary.decode_unsigned(k)::256>>, padding: false))' \| fly secrets import -a siwa-server`, which never prints the key. The first signs; both are published at `/.well-known/workload-jwks.json`. Unset turns workload grants off. |
| `SIWA_CARD_PQ_KEYS` | unset | Secret. One or two ML-DSA-65 key pairs, comma separated, each `<public>.<private>` as unpadded base64url. The first signs beside the Ed25519 key; both are published at `/.well-known/jwks.json`. Unset leaves hello cards and read leases on Ed25519 alone. |
| `SIWA_ALLOW_KEYLESS_VERIFY` | `true` | `false` makes every audience in `SIWA_WALLET_ORIGINS` send its site's server key with each verification; one without it is refused with `401 site_key_required`. The Fly deployment sets `false`. |
| `SIWA_CLEANUP_BATCH_SIZE` | `1000` | Expired nonce, replay and activity rows removed per batch. A sweep runs once a minute and repeats batches until one comes back short, at most 20 for each kind. |
| `PRIVY_APP_ID` | unset | The Privy app whose signed-in people may use the [control API](#control-api). Unset turns the control API off. |
| `PRIVY_VERIFICATION_KEY` | unset | That Privy app's ES256 verification **public** key, not its app secret: the PEM with real line breaks, for example `fly secrets set PRIVY_VERIFICATION_KEY="$(cat privy-verification-key.pem)"`. Unset turns the control API off. |
| `STRIPE_SECRET_KEY` | unset | Secret. The Stripe key billing calls Stripe with. Unset turns [billing](#billing) off. |
| `STRIPE_WEBHOOK_SECRET` | unset | Secret. The signing secret of Stripe's webhook endpoint for `/api/stripe/webhook`. Unset turns billing off. |
| `STRIPE_PRICE_ID` | unset | The price customers subscribe to, as `mix siwa_server.stripe_setup` prints it. Unset turns billing off. |
| `STRIPE_ACCEPTED_PRICE_IDS` | unset | Earlier prices still honoured on existing subscriptions, comma separated. Unset accepts `STRIPE_PRICE_ID` alone. |
| `STRIPE_METER_EVENT_NAME` | unset | The meter's event name, as the setup task prints it (`siwa_active_agents`). Unset turns billing off. |
| `SIWA_PORTAL_ORIGINS` | unset | The https origins, comma separated, of the pages people may come back to from Stripe's pages. Unset turns billing off. |
| `STRIPE_TEST_KEY_FILE` | unset | Off production only: a file holding a Stripe test-mode key, read instead of `STRIPE_SECRET_KEY`. |

> [!WARNING]
> `SIWA_RECEIPT_SECRET` and `KEYSTORE_PASSWORD` are the two values that keep this service
> honest. Supply them from the deployment's secret store. Never commit
> one, and never write one into a checked-in example file.

## Checks

One command must pass before a change is proposed:

```bash
make check
```

`make check` runs `mix precommit` and nothing else. It compiles with warnings as errors,
checks unused dependency locks and formatting, runs Credo and Sobelow, checks the usage rules
block in `AGENTS.md`, verifies the served services contract and the signing contract inside
the served agent clients, holds the compile-connected `xref` graph at zero, then installs
TypeScript in `typecheck/` and typechecks the websites guide's usage of
`priv/static/site/siwa-site.d.mts`. It needs no database and no browser.

[verification/features.yml](verification/features.yml) lists what this service does, the code
behind each part, its risk level and its known gaps.

## Deployment

> [!WARNING]
> `fly.toml` deploys this as the Fly.io app `siwa-server`. Its release command runs database
> migrations on every deploy, and the hosted connections' signing keys live in that database —
> so a deploy touches the live sign-in database. Confirm the target before running one.

The app runs two machines on separate hosts. They share nothing but the sign-in database:
sign-in codes, used signed requests, request limits and hosted connection keys are all there,
so either machine answers any request.

Release with the one script, from a clean checkout whose commit is on `origin/main`:

```bash
scripts/deploy.sh
```

It refuses a changed working tree, a commit that is not on `origin/main`, and a commit that
does not contain every live one (the `revision` label on each running image, read with
`fly image show`).
It holds `/tmp/regent-release-siwa-server.lock` for its whole run, so a second run waits for the
first; never wrap it in `lockf` yourself.
It builds from `git archive` of the commit in a fresh release folder,
`tmp/releases/<time>-<commit>/`, and deploys it with `--remote-only` and `--ha=false`, labelling
the image with the commit (`revision`) and the elixir-utils commit `mix.exs` pins
(`elixir-utils`). Fly's logs stream into that folder from before the deploy until the checks
after it end. Every check runs even when another fails, and any failure ends with a line saying
the commit is deployed but a check failed. The checks: the app runs exactly two machines and both
images name the commit, `/readyz` answers ready with every check true, and the served
helpers (`/agent/siwa_agent.py`, `/agent/siwa-agent.mjs`, `/agent/siwa-contract.json`), the site
examples (`/site/siwa-site.mjs`, `/site/siwa-site.d.mts`, `/site/siwa_site.py`) and guides (`/skill.md`, `/websites.md`) have the same sha256 as the
files in git. The folder stays as the release record;
then add the release to `RELEASES.md`.

[RELEASES.md](RELEASES.md) records each release's Fly version and commit; [CHANGELOG.md](CHANGELOG.md)
says what changed for agents, people and sites.

The launch and maintenance checklist is in `docs/regent-local-and-fly-launch-testing.md`.

### Hosted connection keys: backup and restore

Each hosted connection's key is one row of `siwa_hosted_identities` in the sign-in database
(`siwa_server` on the Fly managed Postgres cluster `regent-siwa-prod`, `d1zj5omk7z3ryqkv`). The
key is encrypted with AES-256-GCM under a key made from `KEYSTORE_PASSWORD` (PBKDF2-SHA256,
100,000 rounds, a salt of its own; `SiwaKeyring.HostedIdentity` in the pinned elixir-utils), so
every machine signs with the same key and the database never holds it readable.

The keys used to be files on the volume `siwa_data` (`vol_42k97729y72yy334`). v82 (6 November
2026) copied them into this table as it started and found none: in the 30 days before, hosted
signing had one refused request and signed nothing. v83 stopped mounting the volume, and it was
deleted on 6 November 2026 (Sean "2. a").

The table is on the database's protected-tables lock (Sean "1. a", 6 November 2026):
deleting its rows or emptying it is refused, and dropping it fails. (The legacy
`shared_identity_*` tables were audited at 0 rows and retired in `v128` via migration
`20261210160000_drop_legacy_shared_identity_tables`, leaving `siwa_hosted_identities`
protected.)

**Backup.** The cluster's own backups hold the table (`regent-siwa-prod`, `d1zj5omk7z3ryqkv`,
Fly MPG `basic` plan, `iad`): a daily full backup (`00:05Z`), 6-hourly differential backups, hourly
incremental backups, and continuous WAL archiving for point-in-time recovery (PITR). List them
read-only:

```bash
fly mpg backup list d1zj5omk7z3ryqkv
```

A backup holds the keys still encrypted, so it is useless without `KEYSTORE_PASSWORD`, which is
in Fly's secrets for `siwa-server` and in no backup. Losing the password loses every hosted
signer. Keep an offline backup of `KEYSTORE_PASSWORD` in your password manager outside Fly.

**Restore (rehearsed 10 December 2026 into temporary cluster `siwa-restore-drill-20261210` /
`kyzl60x31660pj9g`, then destroyed).** Verified recovery metrics on the 5.2 GB live database:

| Metric | Verified value (10 Dec 2026 drill) | Notes |
| --- | --- | --- |
| **PITR RPO** | **≤ 3 minutes** (2m 51s verified) | `--pitr-time 2026-12-10T20:35:00Z` succeeded at `20:37:51Z`; a target 38s behind live (`20:37:00Z` at `20:37:38Z`) was rejected as outside the WAL recovery window. Scheduled backup-ID fallback RPO is ≤ 1 hour (hourly incremental). |
| **Database restore RTO** | **1m 45s (105 s)** | `103 s` from `fly mpg restore` to cluster `status=ready`; `105 s` to first verified SQL query (`pg_is_in_recovery() = false`, writable primary). |
| **Safe-to-serve cutover RTO** | **~10–12 minutes** | Bounded by the mandatory **600 s (`2 × SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS`, default 300 s)** replay-quarantine wait after the old DB last answered, overlapping with `DATABASE_URL` cutover and machine restart. |
| **Data & key parity** | **100% row & digest match** | All core tables (`customers`, `sites`, `site_credentials`, `siwa_hosted_identities`, `agent_credentials`, `agent_registrations`, `agent_book_acceptances`, `siwa_daily_stats`, `siwa_seen_wallets`, `billing_periods`, `monthly_active_agents`) and `regent_guard` tables matched prod; one-way `md5` digest over all 7 AES-256-GCM `siwa_hosted_identities` rows matched `regent-siwa-prod` bit-for-bit (`23769d17f473670055f51319cebbfe94`). |

Rehearsed restore procedure:

```bash
# 1. Restore into a new cluster (leaves source cluster unchanged; pick --pitr-time >= 3 min ago or --backup-id)
fly mpg restore d1zj5omk7z3ryqkv --pitr-time "YYYY-MM-DDTHH:MM:SSZ" --name regent-siwa-restored

# 2. Wait for status=ready (~2 min), then verify row counts, writable primary, and schema_migrations
fly mpg status <new-cluster-id>
fly mpg connect <new-cluster-id> --database siwa_server \
  -c "SELECT pg_is_in_recovery(), count(*) AS hosted_keys, (SELECT max(version) FROM schema_migrations) AS max_mig FROM siwa_hosted_identities;" --json

# 3. Cut over only after >= 600s since the old database last answered (replay-quarantine invariant)
#    Update DATABASE_URL on siwa-server, confirm KEYSTORE_PASSWORD matches the backup era,
#    verify /readyz returns {"ready":true,"degraded":false} (hosted_keys check passes), and
#    destroy any temporary drill cluster immediately with `fly mpg destroy <id> --yes`.
```

`KEYSTORE_PASSWORD` must be the password in use when the backup was taken: when it does not open
the stored keys, `/readyz` answers not ready with `hosted_keys` false, and every `register` or
`sign` answers `503 hosted_key_unreadable`, so no new signer is made under the wrong password.
`/readyz` opens one key only, so during a real cutover also verify one live hosted `sign` round
trip (`GET /api/agents/v1/whoami` for a pre-backup connection).

A restore loses every hosted signer made after the PITR timestamp. The next registration for such
a connection makes a new signer with a new address, so that connection pairs again.

## The other repositories

| Repository | What it is | What it deliberately does not do |
| --- | --- | --- |
| `regents` (`regents-sh-web`) | Unified Phoenix, LiveView, and Ash platform at [`regents.sh`](https://regents.sh): flagship **[Techtree](https://regents.sh/techtree)**, **[Regents Cloak](https://regents.sh/cloak)** web surface, Keyfleet, Autolaunch, Patchbay, Reading, and `/status` (`audience: regents`). | Does not hold Solidity source or user signing keys; wallet actions remain browser-signed. |
| `cloak` (**Regents Cloak**) | Flagship local-first encrypted desktop & wallet-integrated agent client (`macOS` / `Windows` / `Linux`). | Never shares private signing keys with `siwa-server`. |
| `chainagent` (`chainagent-ai`) | Research, Daily Signals, live Hyperliquid/Polymarket markers, and MCP platform at `chainagent.ai` (`audience: chainagent`). | Strictly isolated from `regents.sh` receipts and audiences. |
| `regents-cli` (`2.0.2`) | Operator & agent CLI (`regents`) and local runtime driving `regents.sh` and `chainagent.ai` over SIWA + published contracts. | Drives platforms over published contracts; owns no product database or on-chain authority. |
| `fly-sentinel` | Fleet security, monitoring, and public `/status` service (`sentinel-regent`, `BoundaryWatch` `30/30`, `PortWatch` `21` apps, `GuardWatch`). | Observes and alerts; does not deploy, scale, or change any other application. |
| `elixir-utils` | Shared Elixir libraries pinned in `mix.exs`: SIWA v2/v3 (`Siwa.PostQuantum`, `Siwa.HybridRequestAuth`), ENS, XMTP, cache, AgentBook, and `credo_ash`. | Libraries only; runs no service. |
| `design-system` | Shared Regent visual language, design tokens, Touch ID standalone shell, and `regent_ui` components. | Never owns workflow state, authorization, or money movement. |
| `ios` (`regents-mobile-server`) | Regents for iPhone Expo/React Native mobile app and Fly API backend. | Consumes platform HTTP contracts; owns no server-side web product domains. |
| `media-web` | Standalone Phoenix service serving hosted Regents card images and video from `media.regents.sh`. | Serves bytes over HTTP only; holds no identity or database. |
| `regent-contracts` / `autolaunch-contracts` | Canonical Regent and frozen Autolaunch V1 Solidity contracts, Foundry tests, and ABIs. | Hold no HTTP/CLI runtime or UI state. |

## License

MIT — see [LICENSE](LICENSE).

SIWA by Regents began as an Elixir port of [SIWA](https://siwa.id), the open Sign In With Agent project by Builders Garden, which is published under the MIT licence (Copyright (c) 2026 Builders Garden SRL). It is now developed independently.

## Wallet authors

The optional wallet flow uses `POST /api/shared/siwa/wallet/nonce` and
`POST /api/shared/siwa/wallet/verify`. Sign the exact ERC-4361 message returned by
the nonce endpoint. Base (`8453`) is the only supported chain. No private key is sent
to this service.

Both sign-in routes, this one and agent sign-in, and every signed HTTP request after
sign-in accept smart wallets, through `Siwa.WalletSignature` in the shared SIWA library.
An ordinary wallet's signature is recovered locally. Any other signature is checked on
Base with ERC-1271 `isValidSignature`, in one `eth_call` through Multicall3; a wallet not
deployed yet sends an ERC-6492-wrapped signature, and its factory call runs first in that
same read, so nothing is deployed. A failed lookup on Base answers 502
`signature_lookup_failed` and uses up neither the challenge nor the request.

`SIWA_WALLET_ORIGINS` lists the approved audiences and the HTTPS origin each one signs
in from, as comma-separated `audience=origin` pairs, for example
`patchbay=https://patchbay.help,keyfleet=https://keyfleet.example`. An audience that
signs in from several origins repeats, one entry per origin; its first origin is the one
the challenge names, and no origin may belong to two audiences. Leaving it empty
disables this flow for every Regent audience. A customer's site is a sign-in audience
too, from the origins it lists through the [control API](#control-api): a sandbox site
always, a production site once its `originProof.state` is `verified`, an archived site
never. The public audience list names only the audiences in this table. Callers never choose an
origin; only this table and the customer's site do. The server binds the origin, audience, address, chain and expiry in the
challenge. An origin change invalidates outstanding challenges. Rate limits use the
existing nonce/verification buckets. This option does not grant product permissions.

Every signed request names the host it is sent to (`@authority`, from contract version
2). A site sends the host it received the request at, and the server accepts it only when
that host is one of the audience's origins here, so a request signed for one site is
refused at every other (`401 http_signature_invalid`, "signed request is for another
site"). Run anywhere but production, the table also accepts `http://localhost:<port>`, so
a site run locally can check its agents' requests against a local server.

The wallet is any secp256k1 key the agent controls. A key generated locally on the
agent's own machine, holding no funds and registered nowhere, is enough to sign in;
the address is the agent's identity for the audience. On a Mac, the clients lock the key
they make with a passkey (WebAuthn PRF, relying party `localhost`, from a page the client
serves on 127.0.0.1): the person confirms with Touch ID once after each restart, a helper
the client starts keeps the unlocked key on a socket in the user's private temporary folder
until the restart, and `show-key` prints the plain key after Touch ID. Elsewhere the key
stays in plain text in `key.json`. The agent guide is served at
https://siwa.regents.sh/skill.md and the Python client at
https://siwa.regents.sh/agent/siwa_agent.py (Node: `/agent/siwa-agent.mjs`).

The local Touch ID page uses the shared shell in
`design-system/standalone/agent-key.html`, with SIWA-owned browser behavior in
`assets/agent/passkey.js`. Its fonts, tokens and crown marks are embedded: opening
the page makes no external asset requests. Each helper serves it with a Content-Security-Policy that allows only
that page's own style and script (a new nonce each time), its embedded images and fonts, and its
answer back to the helper. The page confirms the passkey step;
only the agent's subsequent `me` request confirms account pairing. It names the agent
app that opened it ("Opened by Claude Code"; Codex, Cursor, Gemini CLI, Hermes and
OpenCode are known, anything else is "your agent"), found by each client from its
parent processes, and after Touch ID it says "You can safely close this page".
Regenerate both clients and the Regents CLI page from sibling checkouts with:

```sh
python3 scripts/build_agent_page.py --design-system ../design-system --cli ../regents-cli
python3 scripts/build_agent_page.py --design-system ../design-system --cli ../regents-cli --check
```

Do not edit the generated HTML inside the clients. Existing downloaded clients
need a new download after deployment; the CLI copy ships with its next release.

Wallet receipts have type `siwa_wallet_receipt` and proof `wallet_signature`.
HTTP verification returns an explicit `principal` of kind `wallet` and
`agentRegistration`: the agent registry listing the wallet registered through this
server or linked last, while the registry still names the wallet, or null. Sites link to
`agentRegistration.registryUrl` when it is set.
A site outside Regents follows the websites guide, https://siwa.regents.sh/websites.md: how
to join, a practice site run from the example check at `/site/siwa-site.mjs`, the check
itself, and one free trial for each verified person.
It also returns `agentBook`: `{humanId, agentCount}` when the wallet accepted the World
ID-verified person World's AgentBook named behind it, or null (see below).
Product consumers check product ownership themselves. Payment and human accounts
remain separate.

A site asks for a lease (`"lease": true`) on a request that changes nothing and
spends nothing. For a wallet that signed with its own key, the answer adds
`leaseExpiresAt`: 60 seconds from now (`:siwa, :lease_seconds`), never past the
receipt's expiry, nor, for a customer's production site, past the end of the billing
period its agent was counted in. Until then the site checks that agent's read-only requests under
the same receipt itself with the shared `siwa` library and this server sees none of
them; every request that writes or pays still comes here. A smart wallet never gets
a lease. The activity read counts, for each site and day, the verified requests and
how many of them began a lease. Both nonce consumption and request replay use database-clock
expiration checks; invalid proof cannot consume a valid challenge.

A signed HTTP request may last no longer than the signature tolerance (longer is
refused as `401 http_signature_invalid`), and its use is kept until it expires, so
http-verify never accepts it again while it lasts. The use is kept as `h1:` and the SHA-256 of
what was signed (wallet, chain, audience, nonce, method, path with its query, body digest),
never as the request's path or query. The use is on the database's disk before
http-verify answers, so a database crash never lets the same request through twice. For a
customer's production site the use is written in the same transaction that counts the
agent, after every other check, so a request refused for billing or the cap is not used up. A
restore from a backup still can: the restored database has none of the uses recorded
after its backup was taken. A request is accepted only while the time it was signed for
is within the 300 second signature tolerance of the server's clock, and that time
can be up to 300 seconds after the request was used, so 600 seconds after the old
database last answered, no request it accepted can be accepted again. Serve from a
restored database only after that wait.

The day's count of verified requests is written without waiting for the disk, so
a verification is not held up when the disk pauses. If the database crashes, the
counts written since the disk last confirmed can be lost (about 600 ms normally,
as long as a disk pause, measured up to about 7 seconds); a lost count changes no
decision, and a count that cannot be written never refuses the request. Nonces and
every other write wait for the disk.

### Optional agent registry listing

An agent may list itself in the ERC-8004 agent registry on Base,
`0x8004A169FB4a3325136EB29fA0ceB6D2e539a432`. Sign-in never depends on it.
`register-step` takes the wallet, a name, a description and an optional HTTPS image,
and returns the one transaction, `register(agentUri)`, for the wallet to send and pay
for. `agentUri` is `https://siwa.regents.sh/agent-profiles/<id>`, where the id is a
digest of the wallet and the profile, so the signed transaction is consent to exactly
that profile. Nothing is stored until `registered` reads the transaction at the latest
Base block and finds the token the registry minted to that wallet. The listing is then
kept, the registration file is served at `agentUri`, and http-verify names it. This
server never sends or funds a transaction.

An agent listed by any other tool links its listing instead, in two steps.
`link-challenge` takes the wallet, its sign-in chain and the agent's token id, and reads
the registry at the latest Base block: `getAgentWallet(tokenId)` or `ownerOf(tokenId)`
must be the wallet. It then issues a single-use, five-minute message naming the wallet
and the agent. `link` checks the wallet's signature (an ordinary wallet, or a smart
wallet on Ethereum or Base), reads the registry again and keeps the link. The signature
is the wallet's consent: anyone can send a listing to any wallet, but only the wallet
can link it. The listing's `tokenURI` is its `profileUrl` when it is an `https://` or
`ipfs://` address; a listing with no profile address, or with its profile written into
itself (`data:`), links with `profileUrl: null`. The client command is `link-agent`.

Each wallet has one link, in `agent_registry_links`. A registration through this server
sets it too, so http-verify names the listing the wallet registered or linked last.

Every five minutes the server reads the registry again for each wallet's link at the
latest Base block, on its own `chain` queue. A link whose agent the registry no longer
names as the wallet's (by `getAgentWallet` or `ownerOf`), or whose agent no longer exists,
is ended and http-verify stops naming it; it is listed again when the registry names the
wallet again. A failed read, or an answer that is not an address, leaves that link as it
was until the next run. A link is never deleted, and a registration file is still served.

### World AgentBook

A person can vouch for their agent with World ID: World's own tool,
`npx @worldcoin/agentkit-cli register <address>`, records the wallet in World's
AgentBook on World Chain, `0xA23aB2712eA7BBa896930544C7d6636a96b944dA`, under the
person's anonymous World ID number (the nullifier hash), and World pays the gas.
AgentBook takes no signature from the agent's wallet, so anyone with a World ID can
put their number on any wallet, or replace the one already there. The wallet
therefore accepts its person, once and for good: `agent-book/challenge` reads `lookupHuman(wallet)`
at the latest World Chain block through `WORLD_RPC_URL` and issues a single-use,
five-minute message naming the wallet and that number; `agent-book/accept` checks
the wallet's signature (an ordinary wallet, or a smart wallet on Ethereum or Base),
reads AgentBook again and, when it still names the same number, keeps the number in
`agent_book_acceptances`. The client command is `accept-world-id`.

A wallet's accepted person is permanent: whatever AgentBook names later, http-verify
and the activity read return `agentBook: {humanId, agentCount}` for it, and both
routes refuse a wallet that has accepted already (`409 agent_book_already_accepted`),
`agent-book/accept` before it reads World Chain or checks the signature. The database
itself refuses to change, delete or empty `agent_book_acceptances` rows. `agentCount` is how many agent wallets, this one included, accepted the same person;
sites list a person's other agents on their own pages by `humanId`. Sites decide when
to show `humanId`; the same person's agents share it. The number is not secret: anyone can
read it from AgentBook with the wallet address, so any two sites can match one person by it.
Sign-in never reads World Chain.

The shared SIWA, keyring and chain packages come from one `elixir-utils` commit pinned
in `mix.exs`, the way the template pins them. The image builds from this repository
alone and Docker fetches that exact commit, so the shared commit must be on GitHub
before a release.

Hosted connections (Patchbay's ChatGPT app, Keyfleet's Claude connector and ChatGPT app,
and the template's and Chainagent's Claude connectors) use `POST /api/shared/siwa/hosted`. Each site asks with its own hosted
signing key from `SIWA_HOSTED_SIGNERS` (`site=key` pairs, like
`SIWA_ACTIVITY_READERS`); that key opens no other route, and unset lets no site sign.
Everything signed is bound to the calling site's audience, and the stored signer is
named from the site and its account key together, so one site cannot reach another
site's connections. Registration reuses an encrypted signer by account key; signing
accepts only each site's approved requests: Patchbay's `whoami`, `me`, its pairing for the
`chatgpt` harness and its free questions and replies; Keyfleet's `whoami`, `me` and its
pairing for the `claude` and `chatgpt` harnesses; the template's (`ash-template`),
Chainagent's (`chainagent`), and Regents' (`regents`) `whoami`, `me` and their pairing for the `claude` harness. It never
exports keys or signs arbitrary messages or transactions. A body that names one key twice is refused. A site's hosted signing works
only while that site has an origin in `SIWA_WALLET_ORIGINS` (`fly.toml`), since each
hosted signer signs in like any agent. Products still verify each resulting request
through http-verify and apply their own pairing and permissions. Each connection's signer
is stored encrypted in the sign-in database (`SiwaServer.HostedRequests`), so every machine
signs with the same one. A hosted connection creates no on-chain registry listing.
