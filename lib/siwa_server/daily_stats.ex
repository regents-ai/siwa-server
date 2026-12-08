defmodule SiwaServer.DailyStats do
  @moduledoc """
  Public, strictly aggregate 90-day daily SIWA activity counts for `/stats/daily`
  and the Regents System Status North Star board.

  Emits only daily UTC integers (`verified_requests`, `active_wallets`) with zero
  wallet addresses, zero audience names, and zero customer/billing data. Cached
  for 5 minutes in process state so public reads never amplify database load.
  """

  use GenServer

  alias SiwaServer.Repo

  @window_days 90
  @cache_ttl_ms 300_000
  @query_timeout_ms 2_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the cached 90-day daily aggregate stats payload."
  @spec snapshot() :: map()
  def snapshot do
    GenServer.call(__MODULE__, :snapshot, 5_000)
  end

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_call(:snapshot, _from, {fetched_at, payload} = cached) do
    now = System.monotonic_time(:millisecond)

    if now - fetched_at < @cache_ttl_ms do
      {:reply, payload, cached}
    else
      refresh(now, cached)
    end
  end

  def handle_call(:snapshot, _from, nil), do: refresh(System.monotonic_time(:millisecond), nil)

  defp refresh(now, cached) do
    case compute() do
      {:ok, payload} ->
        {:reply, payload, {now, payload}}

      {:error, _reason} ->
        {:reply, fallback_payload(cached), cached}
    end
  end

  defp fallback_payload({_ts, prev}), do: prev
  defp fallback_payload(nil), do: empty_payload(Date.utc_today())

  defp compute do
    today = Date.utc_today()
    first_day = Date.add(today, -(@window_days - 1))

    with {:ok, %{rows: daily_rows}} <-
           Repo.query(
             """
             SELECT day,
                    COALESCE(SUM(accepted), 0)::bigint,
                    COUNT(DISTINCT wallet_address)::bigint
             FROM siwa_agent_daily_activity
             WHERE day >= $1 AND day <= $2
             GROUP BY day
             ORDER BY day ASC
             """,
             [first_day, today],
             timeout: @query_timeout_ms,
             log: false
           ),
         {:ok, %{rows: [[all_requests, all_wallets]]}} <-
           Repo.query(
             """
             SELECT COALESCE(SUM(accepted), 0)::bigint,
                    COUNT(DISTINCT wallet_address)::bigint
             FROM siwa_agent_daily_activity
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

  defp empty_payload(today) do
    days = for offset <- (@window_days - 1)..0//-1, do: Date.to_iso8601(Date.add(today, -offset))
    zeros = List.duplicate(0, @window_days)

    %{
      "generated_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "window_days" => @window_days,
      "days" => days,
      "series" => [
        %{
          "key" => "verified_requests",
          "label" => "Verified signed requests",
          "values" => zeros,
          "total_all_time" => 0
        },
        %{
          "key" => "active_wallets",
          "label" => "Active agent wallets",
          "values" => zeros,
          "total_all_time" => 0
        }
      ]
    }
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(_other), do: 0
end
