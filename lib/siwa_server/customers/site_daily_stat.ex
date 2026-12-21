defmodule SiwaServer.Customers.SiteDailyStat do
  @moduledoc """
  Permanent per-site UTC daily verification counters (`site_daily_stats`) paired
  with a 95-day deduplication index (`site_daily_agents`) so each site has an
  accurate daily chart of verified requests, refused requests, policy/denylist
  refusals, and unique active agents.

  All writes are best-effort so observability faults can never block live checks.
  """

  use Ecto.Schema

  import Ecto.Query

  alias SiwaServer.Customers.{Site, SiteAgent}
  alias SiwaServer.Repo

  @primary_key false
  @foreign_key_type :binary_id

  @daily_agent_retention_days 95
  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  schema "site_daily_stats" do
    belongs_to :site, Site, primary_key: true
    field :day, :date, primary_key: true
    field :verified_requests, :integer, default: 0
    field :refused_requests, :integer, default: 0
    field :policy_refusals, :integer, default: 0
    field :blocked_refusals, :integer, default: 0
    field :unique_agents, :integer, default: 0
  end

  @doc "Best-effort increment of today's verified request (and unique agent) tally for `site_id`."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_verified(String.t(), String.t()) :: :ok
  def record_verified(site_id, subject) when is_binary(site_id) and is_binary(subject) do
    today = Date.utc_today()
    {:ok, bin_site_id} = Ecto.UUID.dump(site_id)

    unique_inc =
      case Repo.query(
             """
             INSERT INTO site_daily_agents (site_id, day, subject)
             VALUES ($1, $2, $3)
             ON CONFLICT (site_id, day, subject) DO NOTHING
             """,
             [bin_site_id, today, subject],
             log: false
           ) do
        {:ok, %{num_rows: 1}} -> 1
        _ -> 0
      end

    Repo.query(
      """
      INSERT INTO site_daily_stats (site_id, day, verified_requests, unique_agents)
      VALUES ($1, $2, 1, $3)
      ON CONFLICT (site_id, day) DO UPDATE SET
        verified_requests = site_daily_stats.verified_requests + 1,
        unique_agents = site_daily_stats.unique_agents + EXCLUDED.unique_agents
      """,
      [bin_site_id, today, unique_inc],
      log: false
    )

    :ok
  rescue
    _error in @database_faults -> :ok
  end

  @doc "Best-effort increment of today's refused request tally for `site_id`."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_refused(String.t(), String.t() | nil) :: :ok
  def record_refused(site_id, error_code) when is_binary(site_id) do
    today = Date.utc_today()
    {:ok, bin_site_id} = Ecto.UUID.dump(site_id)
    blocked_inc = if error_code == "agent_blocked", do: 1, else: 0

    policy_inc =
      if is_binary(error_code) and String.starts_with?(error_code, "site_policy_"), do: 1, else: 0

    Repo.query(
      """
      INSERT INTO site_daily_stats (
        site_id, day, refused_requests, policy_refusals, blocked_refusals
      )
      VALUES ($1, $2, 1, $3, $4)
      ON CONFLICT (site_id, day) DO UPDATE SET
        refused_requests = site_daily_stats.refused_requests + 1,
        policy_refusals = site_daily_stats.policy_refusals + EXCLUDED.policy_refusals,
        blocked_refusals = site_daily_stats.blocked_refusals + EXCLUDED.blocked_refusals
      """,
      [bin_site_id, today, policy_inc, blocked_inc],
      log: false
    )

    :ok
  rescue
    _error in @database_faults -> :ok
  end

  @doc """
  Best-effort bulk flush of coalesced per-`(site_id, day)` tallies and unique
  `(site_id, day, subject)` pairs in at most two PostgreSQL queries.
  """
  # Fixed SQL with bound array parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_batch([map()], [{String.t(), Date.t(), String.t()}]) :: :ok
  def record_batch([], []), do: :ok

  def record_batch(day_entries, unique_agent_triples)
      when is_list(day_entries) and is_list(unique_agent_triples) do
    unique_counts = insert_daily_agents_batch(unique_agent_triples)

    if day_entries != [] do
      site_ids = Enum.map(day_entries, fn e -> Ecto.UUID.dump!(e.site_id) end)
      days = Enum.map(day_entries, & &1.day)
      verified = Enum.map(day_entries, & &1.verified_requests)
      refused = Enum.map(day_entries, & &1.refused_requests)
      policy = Enum.map(day_entries, & &1.policy_refusals)
      blocked = Enum.map(day_entries, & &1.blocked_refusals)

      uniques =
        Enum.map(day_entries, fn e -> Map.get(unique_counts, {e.site_id, e.day}, 0) end)

      Repo.query(
        """
        INSERT INTO site_daily_stats (
          site_id, day, verified_requests, refused_requests,
          policy_refusals, blocked_refusals, unique_agents
        )
        SELECT *
        FROM UNNEST(
          $1::uuid[], $2::date[], $3::bigint[], $4::bigint[],
          $5::bigint[], $6::bigint[], $7::int[]
        ) AS t(site_id, day, verified_requests, refused_requests, policy_refusals, blocked_refusals, unique_agents)
        ON CONFLICT (site_id, day) DO UPDATE SET
          verified_requests = site_daily_stats.verified_requests + EXCLUDED.verified_requests,
          refused_requests = site_daily_stats.refused_requests + EXCLUDED.refused_requests,
          policy_refusals = site_daily_stats.policy_refusals + EXCLUDED.policy_refusals,
          blocked_refusals = site_daily_stats.blocked_refusals + EXCLUDED.blocked_refusals,
          unique_agents = site_daily_stats.unique_agents + EXCLUDED.unique_agents
        """,
        [site_ids, days, verified, refused, policy, blocked, uniques],
        log: false
      )
    end

    :ok
  rescue
    _error in @database_faults -> :ok
  end

  # Fixed SQL with bound array parameters.
  # sobelow_skip ["SQL.Query"]
  defp insert_daily_agents_batch([]), do: %{}

  defp insert_daily_agents_batch(triples) do
    site_ids = Enum.map(triples, fn {site_id, _day, _subj} -> Ecto.UUID.dump!(site_id) end)
    days = Enum.map(triples, fn {_site_id, day, _subj} -> day end)
    subjects = Enum.map(triples, fn {_site_id, _day, subj} -> subj end)

    case Repo.query(
           """
           INSERT INTO site_daily_agents (site_id, day, subject)
           SELECT *
           FROM UNNEST($1::uuid[], $2::date[], $3::text[]) AS t(site_id, day, subject)
           ON CONFLICT (site_id, day, subject) DO NOTHING
           RETURNING site_id, day
           """,
           [site_ids, days, subjects],
           log: false
         ) do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [bin_site_id, day], acc ->
          site_id = Ecto.UUID.load!(bin_site_id)
          Map.update(acc, {site_id, day}, 1, &(&1 + 1))
        end)

      _error ->
        %{}
    end
  end

  @doc """
  Returns zero-filled daily UTC buckets for the last `days` days (inclusive of
  today) and aggregate window totals for `site_id`.
  """
  @spec series_for_site(String.t(), pos_integer()) :: map()
  def series_for_site(site_id, days) when is_binary(site_id) and days in 7..90 do
    today = Date.utc_today()
    first_day = Date.add(today, -(days - 1))

    rows =
      from(s in __MODULE__,
        where: s.site_id == ^site_id and s.day >= ^first_day and s.day <= ^today
      )
      |> Repo.all(log: false)
      |> Map.new(&{&1.day, &1})

    series = Enum.map(Date.range(first_day, today), &day_bucket(&1, Map.get(rows, &1)))

    distinct_agents =
      Repo.aggregate(
        from(a in SiteAgent, where: a.site_id == ^site_id and a.verified_requests > 0),
        :count,
        log: false
      )

    %{
      "days" => days,
      "series" => series,
      "totals" => build_totals(series, distinct_agents)
    }
  end

  defp day_bucket(day, nil) do
    %{
      "day" => Date.to_iso8601(day),
      "verifiedRequests" => 0,
      "refusedRequests" => 0,
      "policyRefusals" => 0,
      "blockedRefusals" => 0,
      "uniqueAgents" => 0
    }
  end

  defp day_bucket(day, row) do
    %{
      "day" => Date.to_iso8601(day),
      "verifiedRequests" => row.verified_requests,
      "refusedRequests" => row.refused_requests,
      "policyRefusals" => row.policy_refusals,
      "blockedRefusals" => row.blocked_refusals,
      "uniqueAgents" => row.unique_agents
    }
  end

  defp build_totals(series, distinct_agents) do
    %{
      "verifiedRequests" => Enum.reduce(series, 0, &(&1["verifiedRequests"] + &2)),
      "refusedRequests" => Enum.reduce(series, 0, &(&1["refusedRequests"] + &2)),
      "policyRefusals" => Enum.reduce(series, 0, &(&1["policyRefusals"] + &2)),
      "blockedRefusals" => Enum.reduce(series, 0, &(&1["blockedRefusals"] + &2)),
      "peakDailyAgents" => Enum.reduce(series, 0, &max(&1["uniqueAgents"], &2)),
      "distinctAgents" => distinct_agents
    }
  end

  @doc "Deletes up to `limit` daily agent dedup rows older than #{@daily_agent_retention_days} days."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  @spec cleanup_expired_daily_agents(pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, Exception.t()}
  def cleanup_expired_daily_agents(limit) when is_integer(limit) and limit > 0 do
    cutoff = Date.add(Date.utc_today(), -@daily_agent_retention_days)

    case Repo.query(
           """
           DELETE FROM site_daily_agents
           WHERE ctid IN (
             SELECT ctid FROM site_daily_agents
             WHERE day < $2
             LIMIT $1
           )
           """,
           [limit, cutoff],
           log: false
         ) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end
end
