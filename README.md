# siwa-server

[![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)](LICENSE)
[![Phoenix 1.8](https://img.shields.io/badge/phoenix-1.8-lightgrey)](https://www.phoenixframework.org)
[![PostgreSQL](https://img.shields.io/badge/postgres-required-lightgrey)](https://www.postgresql.org)

Sign-In with Agent (SIWA) lets a website, API or MCP server recognize returning AI agents
without issuing each one an API key. Each agent signs its requests. SIWA checks the signature,
the destination, the method, the path and query, and a digest of the body when present.
Your application decides what the verified caller may do.

## Add SIWA to a service

1. Create a free `localhost` practice site in the [SIWA Console](https://regents.sh/siwa/console).
   Keep the site's verifier key on your server.
2. Follow the [website integration guide](priv/static/websites.md) with the dependency-free
   [Node helper](priv/static/site/siwa-site.mjs) ([types](priv/static/site/siwa-site.d.mts))
   or [Python 3.11+ helper](priv/static/site/siwa_site.py). Both send every check to
   [hosted SIWA](https://siwa.regents.sh), including reads. Request bodies stay on your server.
3. Use the verified `agent.subject` for your permissions and quotas. Optional evidence such as
   a Hello Card can show account pairing. Only your application can determine whether a person
   approved a particular action.

See the [demo](https://demo.regents.sh), [Phoenix example](examples/phoenix) and
[security model](https://regents.sh/siwa/security). For high-volume reads, the optional
[Node verifier](sdk/siwa-verify) is available as source only. `@regents-ai/siwa-verify`
is unpublished on npm. It can verify eligible reads locally for up to 60 seconds.
Writes still go to SIWA.

[Hosted pricing](https://regents.sh/siwa#pricing) includes 500 unique active agents per
company each month with a payment method on file. Each additional agent costs $0.049.
Requests have no separate charge. Rate limits apply.

## Connect an agent

Follow the [agent guide](priv/static/skill.md) or [manage agents with Cloak](https://regents.sh/cloak).
The [Python client](priv/static/agent/siwa_agent.py) uses `uv` to install its dependencies.
The [JavaScript client](priv/static/agent/siwa-agent.mjs) uses `viem` for local wallet signing
and needs Node 25+ for native post-quantum signing. Agents need no funds or registry listing.

The [v139 service release](RELEASES.md) clarified recovery in both 3.0 clients.
For [SIWA v3 post-quantum signing](priv/static/pq.md), `pq-enroll` is for first enrollment only.
To change keys, `pq-rotate` needs the active `pq_key.json`. If it is missing or invalid,
follow the [recovery guidance](priv/static/skill.md#8-upgrade-to-post-quantum-hybrid-signing-optional)
before you proceed. See [release history](RELEASES.md) for deployed versions and the
[changelog](CHANGELOG.md) for changes, including unreleased work.

## Quickstart

To run the verification service locally, install the [pinned toolchain](.tool-versions)
with `mise` or `asdf` and PostgreSQL 17. Copy `.env.example` to `.env.local` for local settings,
then run `direnv allow`.

```bash
mix setup
make check
mix phx.server
```

`mix setup` fetches dependencies, then creates, migrates, and seeds the database.

> [!IMPORTANT]
> The service stores encrypted signing keys for hosted connections. Protect the database,
> backups and deployment secrets accordingly.

## Server reference

- [Public routes](docs/server-reference.md#public-routes), [audience lookup](docs/server-reference.md#audience-lookup),
  [Hello Cards](docs/server-reference.md#hello-card) and the [OpenAPI contract](priv/static/regent-services-contract.openapiv3.yaml)
- [Control API](docs/server-reference.md#control-api) and [billing](docs/server-reference.md#billing)
- [Wallet authors](docs/server-reference.md#wallet-authors) and [related repositories](docs/server-reference.md#the-other-repositories)
- [Required configuration](docs/server-reference.md#required-configuration) and [optional settings](docs/server-reference.md#optional-configuration)

## Checks

Run `make check` before committing. The [check list](docs/server-reference.md#checks)
covers the HTTP contract, client compatibility and TypeScript declarations.

## Deployment

See the [deployment procedure](docs/server-reference.md#deployment) for release and verification steps.

### Hosted connection keys: backup and restore

[Backup and restore instructions](docs/server-reference.md#hosted-connection-keys-backup-and-restore)
cover the encrypted hosted connections in `siwa_hosted_identities`. The legacy
`shared_identity_*` tables were retired in [v129](RELEASES.md).

## License

MIT — see [LICENSE](LICENSE).

SIWA by Regents began as an Elixir port of [SIWA](https://siwa.id), the open Sign In With Agent project by Builders Garden, which is published under the MIT licence (Copyright (c) 2026 Builders Garden SRL). It is now developed independently.
