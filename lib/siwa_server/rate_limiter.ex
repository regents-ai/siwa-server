defmodule SiwaServer.RateLimiter do
  @moduledoc """
  Fixed-window rate limiter protecting SIWA verification, agent, and control
  endpoints.

  Hot data-plane buckets run in a bounded, concurrent ETS table
  (`SiwaServer.RateLimiter.Store`, matching `ScannerTarpit.Store`) so
  high-throughput verification and read traffic never contends for PostgreSQL
  pool connections. Low-volume cross-machine outbound-I/O and quarantine buckets
  (`:siwa_site_proof`, `:siwa_webhook_quarantine`, `:siwa_billing_invoices`)
  remain backed by PostgreSQL so limits hold strictly across machines.
  """

  alias SiwaServer.Repo

  @table __MODULE__
  @default_max_entries 100_000

  @postgres_buckets [:siwa_site_proof, :siwa_webhook_quarantine, :siwa_billing_invoices]

  @limits %{
    siwa_nonce: [limit: 60, window_ms: 60_000],
    siwa_verify: [limit: 60, window_ms: 60_000],
    siwa_http_verify: [limit: 600, window_ms: 60_000],
    siwa_activity: [limit: 600, window_ms: 60_000],
    # Each hosted signing unlocks the encrypted key store three times, about
    # 140 ms of one CPU on the live machine, so 300 a minute stays inside one CPU.
    siwa_hosted: [limit: 300, window_ms: 60_000],
    siwa_register: [limit: 60, window_ms: 60_000],
    agent_book: [limit: 60, window_ms: 60_000],
    agent_profile: [limit: 600, window_ms: 60_000],
    siwa_computer: [limit: 300, window_ms: 60_000],
    # One site's server checks every signed request its agents send.
    siwa_site: [limit: 3_000, window_ms: 60_000],
    # Counted per customer's site, by its id, however many computers ask with its key.
    siwa_keyed_site: [limit: 6_000, window_ms: 60_000],
    # Counted per calling IP / site key for SDK policy + denylist snapshot polling.
    siwa_lease_state: [limit: 300, window_ms: 60_000],
    # Counted per customer's site: each check reads a file from every origin.
    siwa_site_proof: [limit: 10, window_ms: 60_000],
    # Counted per customer: each read asks Stripe for the customer's invoices.
    siwa_billing_invoices: [limit: 30, window_ms: 60_000],
    # Counted per calling address. An agent looks a site up before each request it signs.
    siwa_audience: [limit: 600, window_ms: 60_000],
    # Counted per calling address. Each card asks a site, and an agent needs one a day.
    siwa_hello_card: [limit: 60, window_ms: 60_000],
    # Counted per calling address for SIWA v3 ML-DSA-65 credential enrollment.
    siwa_pq_enroll: [limit: 30, window_ms: 60_000],
    # Counted per calling address, which is a Regent site's server for all of its people.
    siwa_control_session: [limit: 600, window_ms: 60_000],
    # Public daily aggregate stats endpoint.
    siwa_daily_stats: [limit: 120, window_ms: 60_000],
    # Bounds how many invalid-signature webhook payloads one IP can quarantine per minute.
    siwa_webhook_quarantine: [limit: 10, window_ms: 60_000],
    # Public Agent Wall & Verified Agent Passport read/write budgets.
    siwa_wall_read: [limit: 120, window_ms: 60_000],
    siwa_wall_write: [limit: 30, window_ms: 60_000]
  }

  defmodule Store do
    @moduledoc false
    use GenServer

    @table SiwaServer.RateLimiter
    @cleanup_interval_ms :timer.minutes(1)
    @prune_cooldown_ms 5_000

    def start_link(_opts \\ []) do
      GenServer.start_link(__MODULE__, :ok, name: __MODULE__, hibernate_after: 15_000)
    end

    def request_prune do
      if pid = Process.whereis(__MODULE__), do: send(pid, :prune_now)
      :ok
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

    @doc false
    def prune_expired do
      if :ets.whereis(@table) != :undefined do
        now_ms = System.os_time(:millisecond)
        :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]}])
      else
        0
      end
    end

    defp schedule_cleanup, do: Process.send_after(self(), :cleanup, @cleanup_interval_ms)
  end

  def child_spec(opts), do: Store.child_spec(opts)
  def start_link(opts \\ []), do: Store.start_link(opts)

  @doc "Current number of ETS rate-limit entries (0 when store is not running)."
  @spec size() :: non_neg_integer()
  def size do
    if :ets.whereis(@table) != :undefined, do: :ets.info(@table, :size), else: 0
  end

  @doc "Clears all ETS rate-limit entries (used in unit tests)."
  @spec reset!() :: :ok
  def reset! do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  @doc "Returns which storage backend (`:ets` or `:postgres`) serves `name`."
  @spec backend_for(atom()) :: :ets | :postgres
  def backend_for(name) when name in @postgres_buckets, do: :postgres

  def backend_for(_name) do
    Application.get_env(:siwa_server, :rate_limiter_backend, :ets)
  end

  @doc "Counts one request under `name` and `key`; the wait in ms once full, or `:unavailable`."
  @spec check(atom(), String.t()) :: :ok | {:error, pos_integer() | :unavailable}
  def check(name, key) do
    limits = Map.fetch!(@limits, name)

    case backend_for(name) do
      :ets -> check_ets(name, key, limits)
      :postgres -> check_postgres(name, key, limits)
    end
  end

  defp check_ets(name, key, limits) do
    if :ets.whereis(@table) == :undefined do
      {:error, :unavailable}
    else
      bump_ets_counter(name, key, limits)
    end
  end

  defp bump_ets_counter(name, key, limits) do
    window_ms = Keyword.fetch!(limits, :window_ms)
    limit = Keyword.fetch!(limits, :limit)
    now = System.os_time(:millisecond)
    bucket = div(now, window_ms)
    expires_ms = (bucket + 2) * window_ms
    hashed_key = :crypto.hash(:sha256, key) |> binary_part(0, 16)
    entry_key = {name, hashed_key, bucket}

    if at_capacity?() and not :ets.member(@table, entry_key) do
      Store.request_prune()
      {:error, max((bucket + 1) * window_ms - now, 1)}
    else
      count = :ets.update_counter(@table, entry_key, {2, 1}, {entry_key, 0, expires_ms})

      if count <= limit,
        do: :ok,
        else: {:error, max((bucket + 1) * window_ms - now, 1)}
    end
  end

  defp at_capacity? do
    max_entries =
      Application.get_env(:siwa_server, :rate_limiter_max_entries, @default_max_entries)

    :ets.info(@table, :size) >= max_entries
  end

  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp check_postgres(name, key, limits) do
    window_ms = Keyword.fetch!(limits, :window_ms)
    now = System.os_time(:millisecond)
    bucket = div(now, window_ms)
    expires_at = DateTime.from_unix!((bucket + 2) * window_ms, :millisecond)

    case Repo.query(
           """
           INSERT INTO siwa_rate_limits AS r (name, key, bucket, count, expires_at)
           VALUES ($1, $2, $3, 1, $4)
           ON CONFLICT (name, key, bucket) DO UPDATE SET count = r.count + 1
           RETURNING count
           """,
           [
             Atom.to_string(name),
             :crypto.hash(:sha256, key),
             bucket,
             DateTime.to_naive(expires_at)
           ],
           log: false
         ) do
      {:ok, %{rows: [[count]]}} ->
        if count <= Keyword.fetch!(limits, :limit),
          do: :ok,
          else: {:error, max((bucket + 1) * window_ms - now, 1)}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
    Postgrex.Error -> {:error, :unavailable}
  end

  @doc "Removes expired ETS windows and up to `limit` ended PostgreSQL windows."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  def cleanup_expired(limit) do
    _ets_removed = Store.prune_expired()

    with {:ok, %{num_rows: count}} <-
           Repo.query(
             """
             DELETE FROM siwa_rate_limits
             WHERE (name, key, bucket) IN (
               SELECT name, key, bucket
               FROM siwa_rate_limits
               WHERE expires_at <= (statement_timestamp() AT TIME ZONE 'UTC')
               ORDER BY expires_at
               LIMIT $1
             )
             """,
             [limit],
             log: false
           ),
         do: {:ok, count}
  end
end
