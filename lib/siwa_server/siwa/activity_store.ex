defmodule SiwaServer.Siwa.ActivityStore do
  @moduledoc """
  How much each wallet's agent was verified at each site on each day: one line
  per wallet, audience and UTC day, with the number of verified requests, how
  many of them began a lease (`SiwaServer.Siwa.HttpVerifier`), and when the
  first and the last of them was verified. Reads a site checks itself on a lease
  never reach this server, so they are not counted. Nothing else about a request
  is kept. Lines last 30 days.

  The lines say what arrived for a wallet at a site. Nothing grants, refuses or
  limits on them.
  """

  import Ecto.Query

  alias SiwaServer.{Config, Repo}

  @kept_days 30

  # `synchronous_commit` is set for the transaction this statement runs in. Run on
  # its own, as its one caller does, that is this one statement and nothing else on
  # the connection. Never call `record/2` from inside a transaction that writes
  # anything else: the setting would last to that transaction's end and cover those
  # writes too.
  #
  # "off" answers before the database's disk has confirmed the count. A database
  # crash can then lose the counts written since the disk last confirmed (about
  # 600 ms normally, the whole pause while the disk is pausing). A lost count
  # changes no decision anywhere, so a verification never waits on the disk for it.
  @spec record(String.t(), String.t(), boolean()) :: :ok | {:error, term()}
  def record(wallet_address, audience, lease?) do
    case Repo.query(
           """
           WITH commit_mode AS (
             SELECT set_config('synchronous_commit', 'off', true)
           ), seen AS (
             SELECT clock_timestamp() AT TIME ZONE 'UTC' AS at FROM commit_mode
           ), remember_wallet AS (
             INSERT INTO siwa_seen_wallets (wallet_address, first_seen_day)
             SELECT $1, seen.at::date
             FROM seen
             ON CONFLICT (wallet_address) DO NOTHING
           )
           INSERT INTO siwa_agent_daily_activity
             (wallet_address, audience, day, accepted, leases, first_seen_at, last_seen_at)
           SELECT $1, $2, seen.at::date, 1, $3, seen.at, seen.at
           FROM seen
           ON CONFLICT (wallet_address, audience, day) DO UPDATE
           SET accepted = siwa_agent_daily_activity.accepted + 1,
               leases = siwa_agent_daily_activity.leases + EXCLUDED.leases,
               last_seen_at = GREATEST(siwa_agent_daily_activity.last_seen_at, EXCLUDED.last_seen_at)
           """,
           [String.downcase(wallet_address), audience, if(lease?, do: 1, else: 0)],
           log: false
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Flushes a coalesced batch of `{wallet_address, audience, day}` activity rows
  in one asynchronous-commit PostgreSQL statement (`synchronous_commit = off`),
  updating both `siwa_seen_wallets` and `siwa_agent_daily_activity`.
  """
  # Fixed SQL with bound array parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_batch([map()]) :: :ok | {:error, term()}
  def record_batch([]), do: :ok

  def record_batch(entries) when is_list(entries) do
    wallets = Enum.map(entries, & &1.wallet_address)
    audiences = Enum.map(entries, & &1.audience)
    days = Enum.map(entries, & &1.day)
    accepted = Enum.map(entries, & &1.accepted)
    leases = Enum.map(entries, & &1.leases)
    first_ats = Enum.map(entries, & &1.first_seen_at)
    last_ats = Enum.map(entries, & &1.last_seen_at)

    case Repo.query(
           """
           WITH commit_mode AS (
             SELECT set_config('synchronous_commit', 'off', true)
           ), batch AS (
             SELECT *
             FROM UNNEST(
               $1::text[],
               $2::text[],
               $3::date[],
               $4::bigint[],
               $5::bigint[],
               $6::timestamp[],
               $7::timestamp[]
             ) AS t(wallet_address, audience, day, accepted, leases, first_seen_at, last_seen_at)
             CROSS JOIN commit_mode
           ), remember_wallets AS (
             INSERT INTO siwa_seen_wallets (wallet_address, first_seen_day)
             SELECT wallet_address, MIN(day)
             FROM batch
             GROUP BY wallet_address
             ON CONFLICT (wallet_address) DO UPDATE
             SET first_seen_day = LEAST(siwa_seen_wallets.first_seen_day, EXCLUDED.first_seen_day)
           )
           INSERT INTO siwa_agent_daily_activity
             (wallet_address, audience, day, accepted, leases, first_seen_at, last_seen_at)
           SELECT wallet_address, audience, day, accepted, leases, first_seen_at, last_seen_at
           FROM batch
           ON CONFLICT (wallet_address, audience, day) DO UPDATE
           SET accepted = siwa_agent_daily_activity.accepted + EXCLUDED.accepted,
               leases = siwa_agent_daily_activity.leases + EXCLUDED.leases,
               first_seen_at = LEAST(siwa_agent_daily_activity.first_seen_at, EXCLUDED.first_seen_at),
               last_seen_at = GREATEST(siwa_agent_daily_activity.last_seen_at, EXCLUDED.last_seen_at)
           """,
           [wallets, audiences, days, accepted, leases, first_ats, last_ats],
           log: false
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The wallet's lines at the configured Regent sites whose last verified request
  was at or after `since`, newest day first. At most 30 days for each site, so
  they are read in one answer. A customer's site is never in it: which agents
  use a customer's site is that customer's to see.
  """
  @spec days(String.t(), DateTime.t()) :: [map()]
  def days(wallet_address, since) do
    Repo.all(
      from(line in "siwa_agent_daily_activity",
        where:
          line.wallet_address == ^String.downcase(wallet_address) and
            line.audience in ^Map.keys(Config.wallet_origins()) and
            line.last_seen_at >= ^since and
            line.day > ^kept_since(DateTime.utc_now()),
        order_by: [desc: line.day, asc: line.audience],
        select: %{
          audience: line.audience,
          day: line.day,
          accepted: line.accepted,
          leases: line.leases,
          first_seen_at: type(line.first_seen_at, :utc_datetime_usec),
          last_seen_at: type(line.last_seen_at, :utc_datetime_usec)
        }
      )
    )
  end

  @doc """
  Snapshots every day currently present in `siwa_agent_daily_activity` into the
  permanent `siwa_daily_stats` and `siwa_seen_wallets` tables. Uses `GREATEST`
  so repeated runs and multi-batch deletes can never shrink a day's final count.
  """
  @spec rollup_stats() :: :ok | {:error, term()}
  def rollup_stats do
    case Repo.query(
           """
           WITH rolled_days AS (
             INSERT INTO siwa_daily_stats (day, verified_requests, active_wallets)
             SELECT day,
                    COALESCE(SUM(accepted), 0)::bigint,
                    COUNT(DISTINCT wallet_address)::bigint
             FROM siwa_agent_daily_activity
             GROUP BY day
             ON CONFLICT (day) DO UPDATE
             SET verified_requests = GREATEST(siwa_daily_stats.verified_requests, EXCLUDED.verified_requests),
                 active_wallets = GREATEST(siwa_daily_stats.active_wallets, EXCLUDED.active_wallets)
           )
           INSERT INTO siwa_seen_wallets (wallet_address, first_seen_day)
           SELECT wallet_address, MIN(day)
           FROM siwa_agent_daily_activity
           GROUP BY wallet_address
           ON CONFLICT (wallet_address) DO UPDATE
           SET first_seen_day = LEAST(siwa_seen_wallets.first_seen_day, EXCLUDED.first_seen_day)
           """,
           [],
           log: false
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def cleanup_expired(now, limit) do
    with :ok <- rollup_stats(),
         {:ok, %{num_rows: count}} <-
           Repo.query(
             """
             DELETE FROM siwa_agent_daily_activity
             WHERE (wallet_address, audience, day) IN (
               SELECT wallet_address, audience, day
               FROM siwa_agent_daily_activity
               WHERE day <= $1
               ORDER BY day
               LIMIT $2
             )
             """,
             [kept_since(now), limit],
             log: false
           ) do
      {:ok, count}
    end
  end

  defp kept_since(now), do: now |> DateTime.add(-@kept_days, :day) |> DateTime.to_date()
end
