defmodule SiwaServer.Repo.Migrations.CreateSiwaDailyStats do
  @moduledoc """
  Permanent aggregate daily counts (`siwa_daily_stats`) and distinct wallet
  first-seen records (`siwa_seen_wallets`) so `/stats/daily` keeps true 90-day
  and all-time figures after `siwa_agent_daily_activity`'s 30-day rows are
  pruned. Additive only and backfilled idempotently from existing 30-day data.
  """

  use Ecto.Migration

  def up do
    create table(:siwa_daily_stats, primary_key: false) do
      add :day, :date, primary_key: true
      add :verified_requests, :bigint, null: false, default: 0
      add :active_wallets, :bigint, null: false, default: 0
    end

    create table(:siwa_seen_wallets, primary_key: false) do
      add :wallet_address, :string, primary_key: true
      add :first_seen_day, :date, null: false
    end

    execute("""
    INSERT INTO siwa_daily_stats (day, verified_requests, active_wallets)
    SELECT day,
           COALESCE(SUM(accepted), 0)::bigint,
           COUNT(DISTINCT wallet_address)::bigint
    FROM siwa_agent_daily_activity
    GROUP BY day
    ON CONFLICT (day) DO UPDATE
    SET verified_requests = GREATEST(siwa_daily_stats.verified_requests, EXCLUDED.verified_requests),
        active_wallets = GREATEST(siwa_daily_stats.active_wallets, EXCLUDED.active_wallets)
    """)

    execute("""
    INSERT INTO siwa_seen_wallets (wallet_address, first_seen_day)
    SELECT wallet_address, MIN(day)
    FROM siwa_agent_daily_activity
    GROUP BY wallet_address
    ON CONFLICT (wallet_address) DO UPDATE
    SET first_seen_day = LEAST(siwa_seen_wallets.first_seen_day, EXCLUDED.first_seen_day)
    """)
  end

  def down do
    drop table(:siwa_seen_wallets)
    drop table(:siwa_daily_stats)
  end
end
