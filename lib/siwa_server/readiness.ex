defmodule SiwaServer.Readiness do
  @moduledoc """
  Whether this server can serve sign-in, for `/readyz`.

  `check/0` runs every check now. `answer/0` keeps the last answer for 30
  seconds: `/readyz` is public, so requests share one check. A caller that
  finds the kept answer stale starts the check, and callers arriving meanwhile
  wait for that same answer instead of starting their own.

  The check runs in its own unlinked task, so a crash in it fails only the
  requests waiting for it, never this process. The reasons a check failed can
  name hosts, so they go to the log once per check and never into the public
  answer.
  """

  use GenServer

  require Logger

  alias Siwa.Ethereum
  alias SiwaServer.{Config, HostedRequests, Repo}

  @keep_ms 30_000
  @keep_failure_ms 2_000
  @db_timeout_ms 2_000
  @db_retry_delay_ms 200
  @rpc_timeout_ms 2_000
  @rpc_stream_timeout_ms 5_000

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The kept answer, or a new one when it is stale."
  # Every probe in the check carries its own timeout, so the wait is bounded
  # by them.
  def answer(server \\ __MODULE__) do
    case GenServer.call(server, :answer, :infinity) do
      {:ok, readiness} -> readiness
      {:exit, reason} -> exit(reason)
    end
  end

  @doc "Runs every check now."
  def check do
    base = Config.base_rpc_url()
    ethereum = Config.ethereum_rpc_url()
    world = Config.world_rpc_url()

    rpc_probes = [
      {:base_rpc_chain_id, "BASE_RPC_URL", base, "0x2105"},
      {:ethereum_rpc_chain_id, "ETHEREUM_RPC_URL", ethereum, "0x1"},
      {:world_rpc_chain_id, "WORLD_RPC_URL", world, "0x1e0"}
    ]

    rpc_results =
      SiwaServer.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        rpc_probes,
        fn {key, env_name, url, expected_hex} ->
          {key, rpc_chain_id_check(env_name, url, expected_hex)}
        end,
        max_concurrency: length(rpc_probes),
        timeout: @rpc_stream_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip_with(rpc_probes, fn
        {:ok, {key, res}}, _probe ->
          {key, res}

        {:exit, _reason}, {key, env_name, _url, _expected} ->
          {key, {:error, "#{env_name} probe timed out"}}
      end)
      |> Map.new()

    critical_results = %{
      database: database_check(),
      endpoint_secret: endpoint_secret_check(),
      receipt_secret: receipt_secret_check(),
      # config/runtime.exs refuses to start with a TTL or tolerance that is not a positive integer.
      siwa_ttls: :ok,
      keystore_password: keystore_password_check(),
      hosted_keys: hosted_keys_check()
    }

    advisory_results = %{
      base_rpc_url: rpc_url_check("BASE_RPC_URL", base),
      base_rpc_chain_id: Map.fetch!(rpc_results, :base_rpc_chain_id),
      ethereum_rpc_url: rpc_url_check("ETHEREUM_RPC_URL", ethereum),
      ethereum_rpc_chain_id: Map.fetch!(rpc_results, :ethereum_rpc_chain_id),
      world_rpc_url: rpc_url_check("WORLD_RPC_URL", world),
      world_rpc_chain_id: Map.fetch!(rpc_results, :world_rpc_chain_id)
    }

    results = Map.merge(critical_results, advisory_results)
    checks = Map.new(results, fn {name, result} -> {name, result == :ok} end)
    failures = for {name, {:error, reason}} <- critical_results, into: %{}, do: {name, reason}

    degraded_failures =
      for {name, {:error, reason}} <- advisory_results, into: %{}, do: {name, reason}

    %{
      ready: failures == %{},
      degraded: degraded_failures != %{},
      checks: checks,
      failures: failures,
      degraded_failures: degraded_failures
    }
  end

  @impl true
  def init(opts) do
    check_fun = Keyword.get(opts, :check_fun, &__MODULE__.check/0)
    {:ok, %{kept: nil, in_flight: nil, check_fun: check_fun}}
  end

  @impl true
  def handle_call(:answer, from, state) do
    now = System.monotonic_time(:millisecond)

    cond do
      fresh?(state.kept, now) ->
        {_checked_at, readiness} = state.kept
        {:reply, {:ok, readiness}, state}

      is_tuple(state.in_flight) ->
        {ref, pid, waiters} = state.in_flight
        {:noreply, %{state | in_flight: {ref, pid, [from | waiters]}}}

      true ->
        task = Task.Supervisor.async_nolink(SiwaServer.TaskSupervisor, state.check_fun)
        {:noreply, %{state | in_flight: {task.ref, task.pid, [from]}}}
    end
  end

  @impl true
  def handle_info({ref, readiness}, %{in_flight: {ref, _pid, waiters}} = state) do
    Process.demonitor(ref, [:flush])
    log_failures(readiness.failures)
    log_degraded(readiness.degraded_failures)
    Enum.each(waiters, &GenServer.reply(&1, {:ok, readiness}))
    kept = {System.monotonic_time(:millisecond), readiness}
    {:noreply, %{state | kept: kept, in_flight: nil}}
  end

  @impl true
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{in_flight: {ref, _pid2, waiters}} = state
      ) do
    Enum.each(waiters, &GenServer.reply(&1, {:exit, reason}))
    {:noreply, %{state | in_flight: nil}}
  end

  @impl true
  def handle_info(_other, state), do: {:noreply, state}

  defp fresh?({checked_at, %{ready: true, degraded: false}}, now), do: now - checked_at < @keep_ms
  defp fresh?({checked_at, %{ready: true}}, now), do: now - checked_at < @keep_ms
  defp fresh?({checked_at, %{ready: false}}, now), do: now - checked_at < @keep_failure_ms
  defp fresh?(_kept, _now), do: false

  # Retry once on transient DBConnection queue/socket blips (e.g. a brief
  # PgBouncer/checkpoint wobble during a verification burst) so a single hiccup
  # does not flip /readyz to 503.
  defp database_check do
    case database_ping_once() do
      :ok ->
        :ok

      {:error, %DBConnection.ConnectionError{}} ->
        Process.sleep(@db_retry_delay_ms)
        format_database_check(database_ping_once())

      other ->
        format_database_check(other)
    end
  end

  defp database_ping_once do
    case Repo.query("select 1", [], timeout: @db_timeout_ms) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  @doc false
  @spec format_database_check(term()) :: :ok | {:error, String.t()}
  def format_database_check(:ok), do: :ok

  def format_database_check({:error, error}) when is_struct(error),
    do: {:error, "database query failed (#{inspect(error.__struct__)})"}

  def format_database_check({:error, reason}),
    do: format_sanitized_error("database query failed", reason)

  def format_database_check(_other),
    do: {:error, "database query failed"}

  defp endpoint_secret_check do
    secret = Application.get_env(:siwa_server, SiwaServerWeb.Endpoint, [])[:secret_key_base]

    if is_binary(secret) and String.trim(secret) != "",
      do: :ok,
      else: {:error, "endpoint secret_key_base is not configured"}
  end

  defp receipt_secret_check do
    case Config.receipt_secret() do
      {:ok, _secret} -> :ok
      {:error, _not_configured} -> {:error, "SIWA receipt secret is not configured"}
    end
  end

  defp keystore_password_check do
    password = Config.keystore_password()

    if is_binary(password) and String.trim(password) != "",
      do: :ok,
      else: {:error, "keystore password is not configured"}
  end

  defp hosted_keys_check do
    case HostedRequests.keys_readable(timeout: @db_timeout_ms) do
      :ok ->
        :ok

      {:error, %DBConnection.ConnectionError{}} ->
        Process.sleep(@db_retry_delay_ms)
        format_hosted_keys_check(HostedRequests.keys_readable(timeout: @db_timeout_ms))

      other ->
        format_hosted_keys_check(other)
    end
  end

  @doc false
  @spec format_hosted_keys_check(term()) :: :ok | {:error, String.t()}
  def format_hosted_keys_check(:ok), do: :ok

  def format_hosted_keys_check({:error, :hosted_key_unreadable}),
    do: {:error, "KEYSTORE_PASSWORD does not open the stored hosted keys"}

  def format_hosted_keys_check({:error, %DBConnection.ConnectionError{}}),
    do: {:error, "database connection failed"}

  def format_hosted_keys_check({:error, %Postgrex.Error{}}),
    do: {:error, "database query failed"}

  def format_hosted_keys_check({:error, error}) when is_struct(error),
    do: {:error, "hosted keys check failed (#{inspect(error.__struct__)})"}

  def format_hosted_keys_check({:error, reason}),
    do: format_sanitized_error("hosted keys check failed", reason)

  def format_hosted_keys_check(_other),
    do: {:error, "hosted keys check failed"}

  defp format_sanitized_error(prefix, reason)
       when is_atom(reason) and reason not in [nil, true, false],
       do: {:error, "#{prefix} (#{Atom.to_string(reason)})"}

  defp format_sanitized_error(prefix, {code, _detail})
       when is_atom(code) and code not in [nil, true, false],
       do: {:error, "#{prefix} (#{Atom.to_string(code)})"}

  defp format_sanitized_error(prefix, _reason),
    do: {:error, prefix}

  defp rpc_url_check(env_name, nil), do: {:error, "#{env_name} is not configured"}

  defp rpc_url_check(env_name, url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        :ok

      _invalid ->
        {:error, "#{env_name} is not a valid http(s) url"}
    end
  end

  # Only an http(s) url with a host is probed: the HTTP client raises on any other.
  # Retry once on transient transport/timeout blips (e.g. an idle upstream socket
  # closed by Cloudflare/Alchemy) so a single hiccup does not flip /readyz to 503.
  defp rpc_chain_id_check(env_name, url, expected_hex) do
    with :ok <- rpc_url_check(env_name, url) do
      url
      |> probe_chain_id_once()
      |> maybe_retry_chain_id(url)
      |> chain_id_answer(env_name, expected_hex)
    end
  end

  defp probe_chain_id_once(url) do
    Ethereum.json_rpc(url, "eth_chainId", [],
      timeout_ms: @rpc_timeout_ms,
      finch: SiwaServer.Finch
    )
  end

  defp maybe_retry_chain_id({:error, reason}, url)
       when reason in [:rpc_request_timed_out, :rpc_request_failed] do
    probe_chain_id_once(url)
  end

  defp maybe_retry_chain_id(result, _url), do: result

  defp chain_id_answer({:ok, chain_id}, env_name, expected_hex) when is_binary(chain_id) do
    if String.downcase(chain_id) == expected_hex,
      do: :ok,
      else: {:error, "#{env_name} returned chain id #{chain_id}, expected #{expected_hex}"}
  end

  defp chain_id_answer({:ok, _other}, env_name, _expected_hex),
    do: {:error, "#{env_name} returned an invalid chain id"}

  defp chain_id_answer({:error, reason}, env_name, _expected_hex),
    do: {:error, "#{env_name} chain id probe failed (#{reason_code(reason)})"}

  defp reason_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code({code, _detail}) when is_atom(code), do: Atom.to_string(code)
  defp reason_code(_reason), do: "rpc_failed"

  defp log_failures(failures) do
    for {check, reason} <- failures do
      Logger.warning("readiness check failed check=#{check} reason=#{reason}")
    end
  end

  defp log_degraded(degraded_failures) do
    for {check, reason} <- degraded_failures do
      Logger.warning("readiness optional rpc check degraded check=#{check} reason=#{reason}")

      :telemetry.execute(
        [:siwa_server, :readiness, :degraded],
        %{count: 1},
        %{check: Atom.to_string(check)}
      )
    end
  end
end
