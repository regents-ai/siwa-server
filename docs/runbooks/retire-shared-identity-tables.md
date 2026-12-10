# Runbook: Retire Unused `shared_identity_*` Tables

> [!NOTE]
> **Completed (10 December 2026, `v129`):** Live read-only audit confirmed 0 rows across all three `shared_identity_*` tables and verified hourly Fly MPG backups (`20261210-150111I`). Scoped lock lift (dropping `regent_guard.keep_public__shared_identity_records`, `regent_guard_delete`/`regent_guard_truncate` on `shared_identity_records`, and its `regent_guard.protected_tables` entry while keeping `siwa_hosted_identities` and `siwa_request_replays` fully locked) and table drops shipped in `priv/repo/migrations/20261210160000_drop_legacy_shared_identity_tables.exs`. Kept below for historical reference.

The database on `regent-siwa-prod` (`d1zj5omk7z3ryqkv`) previously carried three legacy tables created in `priv/repo/migrations/20260616120000_create_shared_identity_tables.exs`:

- `shared_identity_records` *(currently covered by the production database's protected-tables lock alongside `siwa_hosted_identities` — see `README.md`)*
- `shared_identity_registration_intents`
- `shared_identity_siwa_nonces`

No module under `lib/` reads or writes any of these three tables. Because `shared_identity_records` is protected by an explicit database lock (`DELETE`, `TRUNCATE`, and `DROP TABLE` fail by design), retiring them requires an intentional, operator-gated maintenance window rather than an ordinary deploy migration.

## Prerequisites

- Explicit founder approval for removing the protected-tables lock **only** on `shared_identity_records` (never touch `siwa_hosted_identities`).
- Access to Fly Managed Postgres (`fly mpg` on cluster `d1zj5omk7z3ryqkv`) using the migration/admin role.

## Step 1 — Read-Only Row-Count Audit

Verify what, if anything, still sits in the three tables before taking any action:

```sql
SELECT 'shared_identity_records' AS table_name, COUNT(*) AS rows FROM shared_identity_records
UNION ALL
SELECT 'shared_identity_registration_intents', COUNT(*) FROM shared_identity_registration_intents
UNION ALL
SELECT 'shared_identity_siwa_nonces', COUNT(*) FROM shared_identity_siwa_nonces;
```

Also inspect the exact lock trigger / policy attached to `shared_identity_records` so you only remove that table's protection:

```sql
SELECT tgname, tgrelid::regclass
FROM pg_trigger
WHERE tgrelid IN ('shared_identity_records'::regclass, 'siwa_hosted_identities'::regclass)
  AND NOT tgisinternal;
```

## Step 2 — Verify Cluster Backup & Cold Archive

1. Confirm a recent full daily backup exists:
   ```bash
   fly mpg backup list d1zj5omk7z3ryqkv
   ```
2. If any of the three tables has rows > 0, take an encrypted local archive dump before lifting the lock:
   ```bash
   pg_dump "$MIGRATION_DATABASE_URL" \
     -t shared_identity_records \
     -t shared_identity_registration_intents \
     -t shared_identity_siwa_nonces \
     --format=custom \
     -f "shared_identity_archive_$(date -u +%Y%m%dT%H%M%SZ).dump"
   ```

## Step 3 — Scoped Lock Lift (Only `shared_identity_records`)

With founder sign-off, remove the protection trigger/rule on `shared_identity_records` **only**, and immediately re-verify that `siwa_hosted_identities` still retains its lock trigger:

```sql
-- Replace <trigger_name> with the exact trigger returned in Step 1 for shared_identity_records ONLY.
DROP TRIGGER <trigger_name> ON shared_identity_records;

-- Confirm siwa_hosted_identities is STILL protected!
SELECT tgname, tgrelid::regclass
FROM pg_trigger
WHERE tgrelid = 'siwa_hosted_identities'::regclass
  AND NOT tgisinternal;
```

## Step 4 — Ship Drop Migration & Update Docs

1. Add a new Ecto migration (`priv/repo/migrations/<timestamp>_drop_legacy_shared_identity_tables.exs`):
   ```elixir
   defmodule SiwaServer.Repo.Migrations.DropLegacySharedIdentityTables do
     use Ecto.Migration

     def up do
       drop_if_exists table(:shared_identity_siwa_nonces)
       drop_if_exists table(:shared_identity_registration_intents)
       drop_if_exists table(:shared_identity_records)
     end

     def down do
       :ok
     end
   end
   ```
2. Update `README.md` (Hosted connection keys section) to note that only `siwa_hosted_identities` remains on the protected-tables lock and `shared_identity_*` was archived and retired.
3. Run `make check && make smoke`, push to `origin/main`, and deploy via `./scripts/deploy.sh`.
