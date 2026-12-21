defmodule SiwaServer.TelemetryBuffer do
  @moduledoc """
  Bounded, coalescing write-behind buffer for non-critical verification
  observability (`SiteVerificationEvent`, `SiteAgent`, `SiteDailyStat`, and
  `ActivityStore`).

  Hot verification requests enqueue lightweight maps and return immediately
  without waiting on five sequential PostgreSQL telemetry writes. Every second
  (or once the batch threshold is reached, and cleanly on `SIGTERM` shutdown),
  this GenServer coalesces counts in memory and flushes compact bulk queries to
  PostgreSQL.

  In `:sync` mode (used by default in `config/test.exs`), writes execute
  synchronously on the caller's process so Ecto SQL Sandbox tests remain
  deterministic without async ownership races. Dedicated buffer tests can run
  in `:buffered` mode and call `flush/0`.
  """

  use GenServer

  alias SiwaServer.Customers.{SiteAgent, SiteDailyStat, SiteVerificationEvent}
  alias SiwaServer.Siwa.ActivityStore

  @flush_interval_ms 1_000
  @max_batch_size 250
  @max_buffered_items 10_000

  @type mode :: :buffered | :sync

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Current dispatch mode (`:buffered` in prod/dev, `:sync` by default in test)."
  @spec mode() :: mode()
  def mode, do: Application.get_env(:siwa_server, :telemetry_buffer_mode, :buffered)

  @doc "Enqueues a 7-day site verification event."
  @spec record_site_event(map()) :: :ok
  def record_site_event(attrs) when is_map(attrs) do
    attrs = Map.put_new_lazy(attrs, :inserted_at, &DateTime.utc_now/0)
    dispatch({:site_event, attrs}, fn -> SiteVerificationEvent.record_batch([attrs]) end)
  end

  @doc "Enqueues a verified site-agent roster update."
  @spec record_site_agent_verified(String.t(), map()) :: :ok
  def record_site_agent_verified(site_id, attrs) when is_binary(site_id) and is_map(attrs) do
    now = DateTime.utc_now()
    entry = verified_agent_delta(site_id, attrs, now)
    dispatch({:site_agent, entry}, fn -> SiteAgent.record_batch([entry]) end)
  end

  @doc "Enqueues a refused site-agent roster counter increment."
  @spec record_site_agent_refused(String.t(), String.t() | nil) :: :ok
  def record_site_agent_refused(_site_id, nil), do: :ok

  def record_site_agent_refused(site_id, subject)
      when is_binary(site_id) and is_binary(subject) do
    now = DateTime.utc_now()
    entry = refused_agent_delta(site_id, subject, now)
    dispatch({:site_agent, entry}, fn -> SiteAgent.record_batch([entry]) end)
  end

  @doc "Enqueues a per-site daily verified request + unique agent tally."
  @spec record_site_daily_verified(String.t(), String.t()) :: :ok
  def record_site_daily_verified(site_id, subject)
      when is_binary(site_id) and is_binary(subject) do
    day = Date.utc_today()

    dispatch(
      {:site_daily_verified, site_id, day, subject},
      fn ->
        SiteDailyStat.record_batch(
          [
            %{
              site_id: site_id,
              day: day,
              verified_requests: 1,
              refused_requests: 0,
              policy_refusals: 0,
              blocked_refusals: 0
            }
          ],
          [{site_id, day, subject}]
        )
      end
    )
  end

  @doc "Enqueues a per-site daily refused request tally."
  @spec record_site_daily_refused(String.t(), String.t() | nil) :: :ok
  def record_site_daily_refused(site_id, error_code) when is_binary(site_id) do
    day = Date.utc_today()
    blocked_inc = if error_code == "agent_blocked", do: 1, else: 0

    policy_inc =
      if is_binary(error_code) and String.starts_with?(error_code, "site_policy_"), do: 1, else: 0

    dispatch(
      {:site_daily_refused, site_id, day, policy_inc, blocked_inc},
      fn ->
        SiteDailyStat.record_batch(
          [
            %{
              site_id: site_id,
              day: day,
              verified_requests: 0,
              refused_requests: 1,
              policy_refusals: policy_inc,
              blocked_refusals: blocked_inc
            }
          ],
          []
        )
      end
    )
  end

  @doc "Enqueues a wallet daily activity rollup entry."
  @spec record_activity(String.t(), String.t(), boolean()) :: :ok
  def record_activity(wallet_address, audience, lease?)
      when is_binary(wallet_address) and is_binary(audience) and is_boolean(lease?) do
    now = DateTime.utc_now()
    entry = activity_delta(wallet_address, audience, lease?, now)

    dispatch({:activity, entry}, fn ->
      case ActivityStore.record_batch([entry]) do
        :ok -> :ok
        {:error, _reason} -> emit_activity_failed()
      end
    end)
  end

  @doc "Synchronously flushes all buffered entries to PostgreSQL."
  @spec flush(GenServer.server()) :: :ok
  def flush(server \\ __MODULE__) do
    if process_alive?(server), do: GenServer.call(server, :flush, 15_000), else: :ok
  end

  @doc "Returns current buffer depth and lifetime flush/drop counters."
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__) do
    if process_alive?(server) do
      GenServer.call(server, :stats, 5_000)
    else
      %{buffered: 0, flushed_batches: 0, dropped: 0}
    end
  end

  # GenServer callbacks

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    interval = Keyword.get(opts, :flush_interval_ms, @flush_interval_ms)
    max_batch = Keyword.get(opts, :max_batch_size, @max_batch_size)
    max_items = Keyword.get(opts, :max_buffered_items, @max_buffered_items)

    state =
      empty_buffers(%{
        flush_interval_ms: interval,
        max_batch_size: max_batch,
        max_buffered_items: max_items,
        flushed_batches: 0,
        dropped: 0,
        timer_ref: nil
      })

    {:ok, schedule_flush(state)}
  end

  @impl GenServer
  def handle_cast({:enqueue, item}, state) do
    if state.buffered >= state.max_buffered_items do
      :telemetry.execute([:siwa_server, :telemetry_buffer, :dropped], %{count: 1}, %{})
      {:noreply, %{state | dropped: state.dropped + 1}}
    else
      state = accumulate(state, item)

      if state.buffered >= state.max_batch_size do
        {:noreply, do_flush(state)}
      else
        {:noreply, state}
      end
    end
  end

  @impl GenServer
  def handle_call(:flush, _from, state) do
    {:reply, :ok, do_flush(state)}
  end

  @impl GenServer
  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       buffered: state.buffered,
       flushed_batches: state.flushed_batches,
       dropped: state.dropped
     }, state}
  end

  @impl GenServer
  def handle_info(:flush_tick, state) do
    state = state |> do_flush() |> schedule_flush()
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    _ = do_flush(state)
    :ok
  end

  # Dispatch & coalescing helpers

  defp dispatch(item, sync_fun) do
    if mode() == :buffered and process_alive?(__MODULE__) do
      GenServer.cast(__MODULE__, {:enqueue, item})
    else
      sync_fun.()
      :ok
    end
  end

  defp process_alive?(name) when is_atom(name), do: not is_nil(Process.whereis(name))
  defp process_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp process_alive?(_other), do: false

  defp empty_buffers(state) do
    Map.merge(state, %{
      buffered: 0,
      events: [],
      site_agents: %{},
      site_daily: %{},
      site_daily_agents: MapSet.new(),
      activities: %{}
    })
  end

  defp schedule_flush(state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    ref = Process.send_after(self(), :flush_tick, state.flush_interval_ms)
    %{state | timer_ref: ref}
  end

  defp accumulate(state, {:site_event, attrs}) do
    %{state | buffered: state.buffered + 1, events: [attrs | state.events]}
  end

  defp accumulate(state, {:site_agent, entry}) do
    key = {entry.site_id, entry.subject}
    merged = Map.update(state.site_agents, key, entry, &merge_agent_delta(&1, entry))
    %{state | buffered: state.buffered + 1, site_agents: merged}
  end

  defp accumulate(state, {:site_daily_verified, site_id, day, subject}) do
    key = {site_id, day}

    daily =
      Map.update(
        state.site_daily,
        key,
        %{
          site_id: site_id,
          day: day,
          verified_requests: 1,
          refused_requests: 0,
          policy_refusals: 0,
          blocked_refusals: 0
        },
        fn acc -> %{acc | verified_requests: acc.verified_requests + 1} end
      )

    agents = MapSet.put(state.site_daily_agents, {site_id, day, subject})

    %{state | buffered: state.buffered + 1, site_daily: daily, site_daily_agents: agents}
  end

  defp accumulate(state, {:site_daily_refused, site_id, day, policy_inc, blocked_inc}) do
    key = {site_id, day}

    daily =
      Map.update(
        state.site_daily,
        key,
        %{
          site_id: site_id,
          day: day,
          verified_requests: 0,
          refused_requests: 1,
          policy_refusals: policy_inc,
          blocked_refusals: blocked_inc
        },
        fn acc ->
          %{
            acc
            | refused_requests: acc.refused_requests + 1,
              policy_refusals: acc.policy_refusals + policy_inc,
              blocked_refusals: acc.blocked_refusals + blocked_inc
          }
        end
      )

    %{state | buffered: state.buffered + 1, site_daily: daily}
  end

  defp accumulate(state, {:activity, entry}) do
    key = {entry.wallet_address, entry.audience, entry.day}
    merged = Map.update(state.activities, key, entry, &merge_activity_delta(&1, entry))
    %{state | buffered: state.buffered + 1, activities: merged}
  end

  defp do_flush(%{buffered: 0} = state), do: state

  defp do_flush(state) do
    count = state.buffered
    events = Enum.reverse(state.events)
    agents = Map.values(state.site_agents)
    daily = Map.values(state.site_daily)
    daily_agents = MapSet.to_list(state.site_daily_agents)
    activities = Map.values(state.activities)

    safe_flush_events(events)
    safe_flush_agents(agents)
    safe_flush_daily(daily, daily_agents)
    safe_flush_activities(activities)

    :telemetry.execute([:siwa_server, :telemetry_buffer, :flushed], %{items: count}, %{})

    state
    |> empty_buffers()
    |> Map.update!(:flushed_batches, &(&1 + 1))
  end

  defp safe_flush_events([]), do: :ok
  defp safe_flush_events(events), do: SiteVerificationEvent.record_batch(events)

  defp safe_flush_agents([]), do: :ok
  defp safe_flush_agents(agents), do: SiteAgent.record_batch(agents)

  defp safe_flush_daily([], []), do: :ok
  defp safe_flush_daily(daily, daily_agents), do: SiteDailyStat.record_batch(daily, daily_agents)

  defp safe_flush_activities([]), do: :ok

  defp safe_flush_activities(activities) do
    case ActivityStore.record_batch(activities) do
      :ok -> :ok
      {:error, _reason} -> emit_activity_failed()
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> emit_activity_failed()
  end

  defp emit_activity_failed do
    :telemetry.execute([:siwa_server, :siwa, :activity, :count_failed], %{}, %{})
  end

  defp verified_agent_delta(site_id, attrs, now) do
    %{
      site_id: site_id,
      subject: Map.fetch!(attrs, :subject),
      first_seen_at: now,
      last_seen_at: now,
      verified_requests: 1,
      refused_requests: 0,
      effective_policy: attrs[:effective_policy] || "ecc_only",
      pq_key_id: attrs[:pq_key_id],
      agent_book_human_id: map_field(attrs[:book], "humanId"),
      agent_book_agent_count: map_field(attrs[:book], "agentCount"),
      erc8004_agent_id: map_field(attrs[:registration], "agentId"),
      erc8004_profile_url: map_field(attrs[:registration], "profileUrl"),
      hello_card_paired_on: map_field(attrs[:hello_card], "pairedOn"),
      hello_card_name: map_field(attrs[:hello_card], "name"),
      hello_card_person: map_field(attrs[:hello_card], "person")
    }
  end

  defp refused_agent_delta(site_id, subject, now) do
    %{
      site_id: site_id,
      subject: subject,
      first_seen_at: now,
      last_seen_at: now,
      verified_requests: 0,
      refused_requests: 1,
      effective_policy: nil,
      pq_key_id: nil,
      agent_book_human_id: nil,
      agent_book_agent_count: nil,
      erc8004_agent_id: nil,
      erc8004_profile_url: nil,
      hello_card_paired_on: nil,
      hello_card_name: nil,
      hello_card_person: nil
    }
  end

  @agent_merge_fields [
    :effective_policy,
    :pq_key_id,
    :agent_book_human_id,
    :agent_book_agent_count,
    :erc8004_agent_id,
    :erc8004_profile_url,
    :hello_card_paired_on,
    :hello_card_name,
    :hello_card_person
  ]

  defp merge_agent_delta(acc, entry) do
    base = %{
      acc
      | first_seen_at: min_dt(acc.first_seen_at, entry.first_seen_at),
        last_seen_at: max_dt(acc.last_seen_at, entry.last_seen_at),
        verified_requests: acc.verified_requests + entry.verified_requests,
        refused_requests: acc.refused_requests + entry.refused_requests
    }

    Enum.reduce(@agent_merge_fields, base, fn field, map ->
      case Map.get(entry, field) do
        nil -> map
        val -> Map.put(map, field, val)
      end
    end)
  end

  defp activity_delta(wallet_address, audience, lease?, now) do
    %{
      wallet_address: String.downcase(wallet_address),
      audience: audience,
      day: DateTime.to_date(now),
      accepted: 1,
      leases: if(lease?, do: 1, else: 0),
      first_seen_at: now,
      last_seen_at: now
    }
  end

  defp merge_activity_delta(acc, entry) do
    %{
      acc
      | accepted: acc.accepted + entry.accepted,
        leases: acc.leases + entry.leases,
        first_seen_at: min_dt(acc.first_seen_at, entry.first_seen_at),
        last_seen_at: max_dt(acc.last_seen_at, entry.last_seen_at)
    }
  end

  defp min_dt(a, b), do: if(DateTime.compare(a, b) == :lt, do: a, else: b)
  defp max_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)

  defp map_field(%{} = map, key), do: Map.get(map, key)
  defp map_field(_other, _key), do: nil
end
