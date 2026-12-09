defmodule SiwaServer.DailyStats do
  @moduledoc """
  Public, strictly aggregate 90-day daily SIWA activity counts for `/stats/daily`
  and the Regents System Status North Star board.

  Reads from the permanent `siwa_daily_stats` and `siwa_seen_wallets` rollups
  combined with live rows in `siwa_agent_daily_activity`, emitting only daily UTC
  integers (`verified_requests`, `active_wallets`) with zero wallet addresses,
  zero audience names, and zero customer/billing data.

  Cached for 5 minutes in a read-concurrent ETS table owned by this process so
  public reads never serialize through one queue. On a database outage, serves
  the last known real snapshot if one exists (never fabricated zeros) or returns
  `{:error, :unavailable}`, and backs off database retries for 15 seconds so
  visitors during an outage cannot hammer Postgres.
  """

  use GenServer

  alias SiwaServer.Repo

  @table __MODULE__
  @window_days 90
  @cache_ttl_ms 300_000
  @failure_backoff_ms 15_000
  @query_timeout_ms 2_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Returns `{:ok, payload, :fresh | :stale}` when a real snapshot is available,
  or `{:error, :unavailable}` when no snapshot has been computed and the database
  cannot be reached.
  """
  @spec snapshot() :: {:ok, map(), :fresh | :stale} | {:error, :unavailable}
  def snapshot do
    now = System.monotonic_time(:millisecond)

    case read_cache() do
      {:ok, fetched_at, payload} when now - fetched_at < @cache_ttl_ms ->
        {:ok, payload, :fresh}

      cached ->
        refresh_through_server(cached)
    end
  end

  @doc "Clears the cached snapshot and outage backoff (for local verification)."
  @spec reset!() :: :ok
  def reset! do
    GenServer.call(__MODULE__, :reset, 5_000)
  end

  defp refresh_through_server(cached) do
    GenServer.call(__MODULE__, :refresh, 5_000)
  catch
    :exit, _reason ->
      case cached do
        {:ok, _fetched_at, payload} -> {:ok, payload, :stale}
        :miss -> {:error, :unavailable}
      end
  end

  defp read_cache do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, :snapshot) do
        [{:snapshot, fetched_at, payload}] -> {:ok, fetched_at, payload}
        [] -> :miss
      end
    else
      :miss
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{cached: nil, retry_after: nil}}
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{cached: nil, retry_after: nil}}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    now = System.monotonic_time(:millisecond)

    cond do
      fresh?(state.cached, now) ->
        {_fetched_at, payload} = state.cached
        {:reply, {:ok, payload, :fresh}, state}

      backed_off?(state.retry_after, now) ->
        {:reply, fallback(state.cached), state}

      true ->
        refresh(now, state)
    end
  end

  defp fresh?({fetched_at, _payload}, now), do: now - fetched_at < @cache_ttl_ms
  defp fresh?(nil, _now), do: false

  defp backed_off?(retry_after, now) when is_integer(retry_after), do: now < retry_after
  defp backed_off?(nil, _now), do: false

  defp refresh(now, state) do
    case compute() do
      {:ok, payload} ->
        :ets.insert(@table, {:snapshot, now, payload})
        {:reply, {:ok, payload, :fresh}, %{cached: {now, payload}, retry_after: nil}}

      {:error, _reason} ->
        next_state = %{state | retry_after: now + @failure_backoff_ms}
        {:reply, fallback(state.cached), next_state}
    end
  end

  defp fallback({_fetched_at, prev}), do: {:ok, prev, :stale}
  defp fallback(nil), do: {:error, :unavailable}

  defp compute do
    today = Date.utc_today()
    first_day = Date.add(today, -(@window_days - 1))

    with {:ok, %{rows: daily_rows}} <-
           Repo.query(
             """
             WITH live_daily AS (
               SELECT day,
                      COALESCE(SUM(accepted), 0)::bigint AS verified_requests,
                      COUNT(DISTINCT wallet_address)::bigint AS active_wallets
               FROM siwa_agent_daily_activity
               WHERE day >= $1 AND day <= $2
               GROUP BY day
             )
             SELECT COALESCE(s.day, l.day) AS day,
                    GREATEST(COALESCE(s.verified_requests, 0), COALESCE(l.verified_requests, 0))::bigint,
                    GREATEST(COALESCE(s.active_wallets, 0), COALESCE(l.active_wallets, 0))::bigint
             FROM siwa_daily_stats s
             FULL OUTER JOIN live_daily l ON l.day = s.day
             WHERE COALESCE(s.day, l.day) >= $1 AND COALESCE(s.day, l.day) <= $2
             ORDER BY day ASC
             """,
             [first_day, today],
             timeout: @query_timeout_ms,
             log: false
           ),
         {:ok, %{rows: [[all_requests, all_wallets]]}} <-
           Repo.query(
             """
             WITH live_daily AS (
               SELECT day,
                      COALESCE(SUM(accepted), 0)::bigint AS verified_requests
               FROM siwa_agent_daily_activity
               GROUP BY day
             ),
             merged_requests AS (
               SELECT COALESCE(SUM(
                 GREATEST(COALESCE(s.verified_requests, 0), COALESCE(l.verified_requests, 0))
               ), 0)::bigint AS total_requests
               FROM siwa_daily_stats s
               FULL OUTER JOIN live_daily l ON l.day = s.day
             ),
             all_wallets AS (
               SELECT COUNT(*)::bigint AS total_wallets
               FROM (
                 SELECT wallet_address FROM siwa_seen_wallets
                 UNION
                 SELECT wallet_address FROM siwa_agent_daily_activity
               ) AS distinct_wallets
             )
             SELECT merged_requests.total_requests, all_wallets.total_wallets
             FROM merged_requests, all_wallets
             """,
             [],
             timeout: @query_timeout_ms,
             log: false
           ) do
      by_day =
        Map.new(daily_rows, fn [day, reqs, wallets] ->
          {day, {to_int(reqs), to_int(wallets)}}
        end)

      days = for offset <- (@window_days - 1)..0//-1, do: Date.add(today, -offset)
      day_labels = Enum.map(days, &Date.to_iso8601/1)

      {requests, wallets} =
        days
        |> Enum.map(&Map.get(by_day, &1, {0, 0}))
        |> Enum.unzip()

      {:ok,
       %{
         "generated_at" =>
           DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
         "window_days" => @window_days,
         "days" => day_labels,
         "series" => [
           %{
             "key" => "verified_requests",
             "label" => "Verified signed requests",
             "values" => requests,
             "total_all_time" => to_int(all_requests)
           },
           %{
             "key" => "active_wallets",
             "label" => "Active agent wallets",
             "values" => wallets,
             "total_all_time" => to_int(all_wallets)
           }
         ]
       }}
    end
  rescue
    DBConnection.ConnectionError -> {:error, :db_unavailable}
    Postgrex.Error -> {:error, :db_error}
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(_other), do: 0
end
