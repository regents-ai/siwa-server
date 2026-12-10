defmodule SiwaServer.Repo.Migrations.AddPerOriginProofsSitePoliciesDenylistAndEvents do
  use Ecto.Migration

  def up do
    alter table(:sites) do
      add :verified_origins, {:array, :string}, null: false, default: []
      add :origin_proof_results, :map, null: false, default: %{}
      add :require_pq_hybrid, :boolean, null: false, default: false
      add :require_agent_book, :boolean, null: false, default: false
      add :require_erc8004, :boolean, null: false, default: false
    end

    # Backfill already-verified production sites so their existing origins stay live.
    execute """
    UPDATE sites
    SET verified_origins = origins,
        origin_proof_results = (
          SELECT coalesce(
            jsonb_object_agg(
              origin,
              jsonb_build_object(
                'state', 'verified',
                'checkedAt', coalesce(to_char(origin_proof_checked_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')),
                'verifiedAt', coalesce(to_char(origin_proof_verified_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
              )
            ),
            '{}'::jsonb
          )
          FROM unnest(origins) AS origin
        )
    WHERE environment = 'production' AND origin_proof = 'verified'
    """

    create table(:site_blocked_agents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :site_id, references(:sites, type: :binary_id, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :value, :string, null: false
      add :reason, :string

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create constraint(:site_blocked_agents, :site_blocked_agents_kind_valid,
             check: "kind IN ('subject', 'human')"
           )

    create unique_index(:site_blocked_agents, [:site_id, :kind, :value],
             name: :site_blocked_agents_site_kind_value_idx
           )

    create index(:site_blocked_agents, [:site_id, :inserted_at])

    create table(:site_verification_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :site_id, references(:sites, type: :binary_id, on_delete: :delete_all), null: false
      add :outcome, :string, null: false
      add :http_status, :integer, null: false
      add :error_code, :string
      add :method, :string, null: false
      add :path, :string, null: false
      add :authority, :string
      add :subject, :string
      add :effective_policy, :string
      add :has_agent_book, :boolean, null: false, default: false
      add :has_erc8004, :boolean, null: false, default: false
      add :latency_ms, :integer, null: false, default: 0
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create constraint(:site_verification_events, :site_verification_events_outcome_valid,
             check: "outcome IN ('verified', 'refused')"
           )

    create index(:site_verification_events, [:site_id, :inserted_at])
    create index(:site_verification_events, [:inserted_at])
  end

  def down do
    drop table(:site_verification_events)
    drop table(:site_blocked_agents)

    alter table(:sites) do
      remove :require_erc8004
      remove :require_agent_book
      remove :require_pq_hybrid
      remove :origin_proof_results
      remove :verified_origins
    end
  end
end
