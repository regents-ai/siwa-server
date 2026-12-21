defmodule SiwaServer.Billing.AgentCache do
  @moduledoc """
  Bounded per-period ETS membership cache in front of `SiwaServer.Billing.count_agent/3`.

  Once an agent subject is durably committed into `monthly_active_agents` for a
  `billing_period_id` (rows are never removed while a period is active), repeat
  verifications for that `(period_id, subject)` return `{:ok, false}` directly
  from ETS without issuing redundant `INSERT ... ON CONFLICT DO NOTHING` queries.

  Safety invariants:
    * Entries are populated ONLY after PostgreSQL durably commits the agent row
      (never inside an uncommitted transaction that could still roll back on
      `402 agent_cap_reached` or a transient commit error).
    * Keys include `billing_period_id`, so rolling into a new period always hits
      PostgreSQL to enforce the new period's spend cap.
    * `Billing.period_to_count/1` still checks subscription status before calling
      `count_agent/3`, so canceled/unpaid subscriptions never bypass `402 billing_required`.
    * Capacity is strictly bounded (`@default_max_entries`); when full, unseen
      entries simply fall through to PostgreSQL with zero loss of billing accuracy.
  """

  use GenServer

  @table __MODULE__
  @default_max_entries 100_000
  @cleanup_interval_ms :timer.minutes(5)
  @prune_cooldown_ms 10_000

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__, hibernate_after: 15_000)
  end

  @doc "True when `(period_id, subject)` is cached as already durably counted."
  @spec member?(String.t(), String.t()) :: boolean()
  def member?(period_id, subject) when is_binary(period_id) and is_binary(subject) do
    if :ets.whereis(@table) != :undefined do
      now_s = System.os_time(:second)

      case :ets.lookup(@table, {period_id, subject}) do
        [{_, expires_s}] when expires_s > now_s -> true
        _other -> false
      end
    else
      false
    end
  end

  @doc "Records `(period_id, subject)` as durably counted until `period_ends_at`."
  @spec put(String.t(), DateTime.t(), String.t()) :: :ok
  def put(period_id, %DateTime{} = period_ends_at, subject)
      when is_binary(period_id) and is_binary(subject) do
    if :ets.whereis(@table) != :undefined do
      key = {period_id, subject}
      expires_s = DateTime.to_unix(period_ends_at, :second) + 60

      if at_capacity?() and not :ets.member(@table, key) do
        request_prune()
      else
        :ets.insert(@table, {key, expires_s})
      end
    end

    :ok
  end

  @doc "Current number of cached `(period_id, subject)` entries."
  @spec size() :: non_neg_integer()
  def size do
    if :ets.whereis(@table) != :undefined, do: :ets.info(@table, :size), else: 0
  end

  @doc "Clears all cached entries (used in unit tests)."
  @spec reset!() :: :ok
  def reset! do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  defp request_prune do
    if pid = Process.whereis(__MODULE__), do: send(pid, :prune_now)
    :ok
  end

  defp at_capacity? do
    max_entries =
      Application.get_env(:siwa_server, :billing_agent_cache_max_entries, @default_max_entries)

    :ets.info(@table, :size) >= max_entries
  end

  @impl GenServer
  def init(:ok) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_cleanup()
    {:ok, %{last_prune_ms: nil}}
  end

  @impl GenServer
  def handle_info(:cleanup, state) do
    prune_expired()
    schedule_cleanup()
    {:noreply, %{state | last_prune_ms: System.monotonic_time(:millisecond)}}
  end

  @impl GenServer
  def handle_info(:prune_now, state) do
    now_ms = System.monotonic_time(:millisecond)

    if is_nil(state.last_prune_ms) or now_ms - state.last_prune_ms >= @prune_cooldown_ms do
      prune_expired()
      {:noreply, %{state | last_prune_ms: now_ms}}
    else
      {:noreply, state}
    end
  end

  defp prune_expired do
    now_s = System.os_time(:second)
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", now_s}], [true]}])
  end

  defp schedule_cleanup, do: Process.send_after(self(), :cleanup, @cleanup_interval_ms)
end
