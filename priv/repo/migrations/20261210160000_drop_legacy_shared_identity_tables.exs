defmodule SiwaServer.Repo.Migrations.DropLegacySharedIdentityTables do
  @moduledoc """
  Retires the three unused `shared_identity_*` legacy tables created in
  `20260616120000_create_shared_identity_tables.exs` (audited at 0 rows on
  production `regent-siwa-prod`, `d1zj5omk7z3ryqkv`).

  Scoped lock lift removes the `regent_guard` view, triggers, and registry row
  for `public.shared_identity_records` ONLY. `siwa_hosted_identities` and
  `siwa_request_replays` remain untouched and fully protected.
  """

  use Ecto.Migration

  def up do
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'regent_guard') THEN
        DROP VIEW IF EXISTS regent_guard.keep_public__shared_identity_records;

        IF to_regclass('public.shared_identity_records') IS NOT NULL THEN
          DROP TRIGGER IF EXISTS regent_guard_delete ON public.shared_identity_records;
          DROP TRIGGER IF EXISTS regent_guard_truncate ON public.shared_identity_records;
        END IF;

        IF to_regclass('regent_guard.protected_tables') IS NOT NULL THEN
          DELETE FROM regent_guard.protected_tables
          WHERE qualified = 'public.shared_identity_records';
        END IF;
      END IF;
    END
    $$;
    """)

    drop_if_exists table(:shared_identity_siwa_nonces)
    drop_if_exists table(:shared_identity_registration_intents)
    drop_if_exists table(:shared_identity_records)
  end

  def down do
    :ok
  end
end
