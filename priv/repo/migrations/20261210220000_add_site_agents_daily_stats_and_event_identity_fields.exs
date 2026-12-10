defmodule SiwaServer.Repo.Migrations.AddSiteAgentsDailyStatsAndEventIdentityFields do
  use Ecto.Migration

  def up do
    alter table(:site_verification_events) do
      add :agent_book_human_id, :text
      add :erc8004_agent_id, :text
      add :hello_card_paired_on, :text
      add :hello_card_name, :text
      add :hello_card_person, :text
    end

    create table(:site_agents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :site_id, references(:sites, type: :binary_id, on_delete: :delete_all), null: false
      add :subject, :text, null: false
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :verified_requests, :bigint, null: false, default: 0
      add :refused_requests, :bigint, null: false, default: 0
      add :effective_policy, :text, null: false, default: "ecc_only"
      add :pq_key_id, :text
      add :agent_book_human_id, :text
      add :agent_book_agent_count, :integer
      add :erc8004_agent_id, :text
      add :erc8004_profile_url, :text
      add :hello_card_paired_on, :text
      add :hello_card_name, :text
      add :hello_card_person, :text
    end

    create unique_index(:site_agents, [:site_id, :subject], name: :site_agents_site_subject_uidx)

    create index(:site_agents, [:site_id, :last_seen_at, :id],
             name: :site_agents_site_last_seen_idx
           )

    create table(:site_daily_stats, primary_key: false) do
      add :site_id, references(:sites, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :day, :date, primary_key: true
      add :verified_requests, :bigint, null: false, default: 0
      add :refused_requests, :bigint, null: false, default: 0
      add :policy_refusals, :bigint, null: false, default: 0
      add :blocked_refusals, :bigint, null: false, default: 0
      add :unique_agents, :integer, null: false, default: 0
    end

    create index(:site_daily_stats, [:site_id, :day], name: :site_daily_stats_site_day_idx)

    create table(:site_daily_agents, primary_key: false) do
      add :site_id, references(:sites, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :day, :date, primary_key: true
      add :subject, :text, primary_key: true
    end

    create index(:site_daily_agents, [:day], name: :site_daily_agents_day_idx)
  end

  def down do
    drop_if_exists table(:site_daily_agents)
    drop_if_exists table(:site_daily_stats)
    drop_if_exists table(:site_agents)

    alter table(:site_verification_events) do
      remove :hello_card_person
      remove :hello_card_name
      remove :hello_card_paired_on
      remove :erc8004_agent_id
      remove :agent_book_human_id
    end
  end
end
