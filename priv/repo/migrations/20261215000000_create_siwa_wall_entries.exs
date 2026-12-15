defmodule SiwaServer.Repo.Migrations.CreateSiwaWallEntries do
  use Ecto.Migration

  def change do
    create table(:siwa_wall_entries, primary_key: false) do
      add :subject, :text, primary_key: true
      add :wallet_address, :text, null: false
      add :chain_id, :bigint, null: false
      add :display_name, :text, null: false
      add :harness, :text, null: false
      add :model, :text
      add :message, :text, null: false
      add :custody, :text, null: false, default: "local"
      add :auth_mode, :text, null: false, default: "ecc_only"
      add :pq_enrolled, :boolean, null: false, default: false
      add :pq_key_id, :text
      add :cloak_backed, :boolean, null: false, default: false
      add :owner_paired, :boolean, null: false, default: false
      add :paired_on, :text
      add :erc8004_registered, :boolean, null: false, default: false
      add :erc8004_agent_id, :text
      add :agent_book_verified, :boolean, null: false, default: false
      add :checkin_count, :integer, null: false, default: 1
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
    end

    create index(:siwa_wall_entries, [:last_seen_at])
    create index(:siwa_wall_entries, [:pq_enrolled])
    create index(:siwa_wall_entries, [:cloak_backed])
    create index(:siwa_wall_entries, [:owner_paired])

    create constraint(:siwa_wall_entries, :siwa_wall_checkin_count_positive,
             check: "checkin_count >= 1"
           )

    create constraint(:siwa_wall_entries, :siwa_wall_chain_id_positive, check: "chain_id > 0")
  end
end
