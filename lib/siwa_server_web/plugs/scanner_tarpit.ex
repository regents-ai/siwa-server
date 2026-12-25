defmodule SiwaServerWeb.Plugs.ScannerTarpit do
  @moduledoc """
  Lightweight ETS sliding-window edge tarpit that runs before `Plug.Parsers`
  and `SiwaServerWeb.Router` to shed high-rate scanners and DAST probes with
  instant `429 Too Many Requests` before they touch Postgres, Oban, or crypto.

  Tracks strikes per client IP (normalized via `Fly-Client-IP` behind Fly's
  proxy, `/64` for IPv6, hashed in ETS memory only and never logged or
  persisted):

    * Malformed non-UTF-8 paths, queries, or `x-siwa-*` headers add heavy
      strikes and fail closed immediately.
    * Known secret/CMS/path-traversal recon probes (`/.env`, `/.git/`,
      `/wp-login.php`, etc.) add heavy strikes and fail closed immediately.
    * Repeated `400`/`401`/`404` responses accumulate strikes over a 60-second
      window; crossing the threshold places the IP in a 120-second tarpit.
      Site-to-service routes (`http-verify`, `lease-state`, `activity`,
      `hosted`, `control`, and Stripe webhooks) are exempt from status-burst
      strikes because a site's server speaks for all of its agents and users
      and already enforces its own `SiwaServer.RateLimiter` allowances.
      Unauthenticated `missing_key` probes on `activity` and `hosted`
      explicitly opt into status-burst strikes via `mark_missing_key/1`, while
      keyed requests (both valid and `invalid_key`) stay exempt; heavy
      malformed-UTF-8 and recon-probe checks still apply on every non-exempt
      route.

  Emits `[:siwa_server, :scanner_tarpit, :blocked]` telemetry counters scraped
  by Fly Sentinel.
  """

  import Plug.Conn

  @behaviour Plug

  @table __MODULE__
  @window_seconds 60
  @heavy_threshold 6
  @status_threshold 90
  @ban_seconds 120
  @default_max_entries 50_000

  @behind_fly_proxy Application.compile_env!(:siwa_server, :behind_fly_proxy)

  @recon_regex ~r/(?:^|\/)(?:\.env(?:\.[^\/]*)?|\.git(?:\/|$)|\.aws(?:\/|$)|\.ssh(?:\/|$)|\.ds_store|wp-login\.php|wp-admin(?:\/|$)|xmlrpc\.php|phpmyadmin(?:\/|$)|cgi-bin(?:\/|$)|vendor\/phpunit|etc\/passwd)(?:$|\/|\?)/i

  defmodule Store do
    @moduledoc false
    use GenServer

    @table SiwaServerWeb.Plugs.ScannerTarpit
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

    defp prune_expired do
      now = System.monotonic_time(:second)

      :ets.select_delete(@table, [
        {{{:ban, :_}, :"$1"}, [{:"=<", :"$1", now}], [true]},
        {{{:heavy, :_, :_}, :_, :"$1"}, [{:"=<", :"$1", now}], [true]},
        {{{:status, :_, :_}, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}
      ])
    end

    defp schedule_cleanup, do: Process.send_after(self(), :cleanup, @cleanup_interval_ms)
  end

  def child_spec(opts), do: Store.child_spec(opts)
  def start_link(opts \\ []), do: Store.start_link(opts)

  @doc "Current number of ETS entries held by the tarpit (0 when table is not started)."
  @spec size() :: non_neg_integer()
  def size do
    if :ets.whereis(@table) != :undefined, do: :ets.info(@table, :size), else: 0
  end

  @doc "Clears all tarpit entries (used in unit tests)."
  @spec reset!() :: :ok
  def reset! do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  @doc """
  Marks a request on a site-to-service route as missing its required
  authorization key so `ScannerTarpit` counts the resulting `401` toward the
  caller IP's status-burst strike bucket without penalizing keyed requests.
  """
  @spec mark_missing_key(Plug.Conn.t()) :: Plug.Conn.t()
  def mark_missing_key(conn), do: put_private(conn, :scanner_tarpit_missing_key, true)

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    enabled? =
      Keyword.get_lazy(opts, :enabled, fn ->
        Application.get_env(:siwa_server, :scanner_tarpit_enabled, true)
      end)

    if enabled? and :ets.whereis(@table) != :undefined and not exempt_path?(conn.request_path) do
      key = client_key(conn)
      now = System.monotonic_time(:second)

      case ban_remaining(key, now) do
        remaining when remaining > 0 ->
          emit_blocked(:tarpit_active)
          reject_429(conn, remaining)

        0 ->
          inspect_request(conn, key, now)
      end
    else
      conn
    end
  end

  defp inspect_request(conn, key, now) do
    cond do
      malformed_utf8_request?(conn) ->
        handle_heavy_strike(
          conn,
          key,
          now,
          :malformed_utf8,
          :malformed_utf8_refused,
          &reject_400/1
        )

      recon_probe?(conn.request_path) ->
        handle_heavy_strike(conn, key, now, :recon_probe, :recon_probe_refused, &reject_404/1)

      site_to_service_route?(conn) ->
        register_before_send(conn, &record_site_route_strike(&1, key))

      true ->
        register_before_send(conn, &record_response_strike(&1, key))
    end
  end

  defp record_site_route_strike(
         %{status: status, private: %{scanner_tarpit_missing_key: true}} = conn,
         key
       )
       when status in [400, 401, 404] do
    record_response_strike(conn, key)
  end

  defp record_site_route_strike(conn, _key), do: conn

  defp handle_heavy_strike(conn, key, now, ban_reason, refuse_reason, refuse_fun) do
    case add_strike(:heavy, key, now) do
      :at_cap ->
        emit_blocked(:ets_cap_shed)
        reject_429(conn, @ban_seconds)

      strikes when strikes >= @heavy_threshold ->
        ban(key, now)
        emit_blocked(ban_reason)
        reject_429(conn, @ban_seconds)

      _below ->
        emit_blocked(refuse_reason)
        refuse_fun.(conn)
    end
  end

  defp record_response_strike(%{status: status} = conn, key) when status in [400, 401, 404] do
    now = System.monotonic_time(:second)

    case add_strike(:status, key, now) do
      strikes when is_integer(strikes) and strikes >= @status_threshold -> ban(key, now)
      _other -> :ok
    end

    conn
  end

  defp record_response_strike(conn, _key), do: conn

  defp malformed_utf8_request?(conn) do
    not String.valid?(conn.request_path) or
      not String.valid?(conn.query_string) or
      Enum.any?(conn.req_headers, fn {name, value} ->
        String.starts_with?(name, "x-siwa-") and not String.valid?(value)
      end)
  end

  defp recon_probe?(path) do
    String.contains?(path, ["\0", "%00", "../", "..%2f", "..%2F"]) or
      Regex.match?(@recon_regex, path)
  end

  defp exempt_path?(path) when path in ["/healthz", "/readyz", "/.well-known/jwks.json"], do: true
  defp exempt_path?(_), do: false

  defp site_to_service_route?(%Plug.Conn{method: method, path_info: path_info}),
    do: site_to_service_route?(method, path_info)

  defp site_to_service_route?("POST", ["api", "shared", "siwa", name])
       when name in ["http-verify", "activity", "hosted"],
       do: true

  defp site_to_service_route?("GET", ["api", "shared", "siwa", "lease-state"]), do: true

  defp site_to_service_route?("POST", ["api", "stripe", "webhook"]), do: true
  defp site_to_service_route?("POST", ["api", "control", "v1", "session"]), do: true
  defp site_to_service_route?("GET", ["api", "control", "v1", "account"]), do: true

  defp site_to_service_route?(method, ["api", "control", "v1", "customer"])
       when method in ["POST", "PATCH"],
       do: true

  defp site_to_service_route?("PUT", ["api", "control", "v1", "cap"]), do: true
  defp site_to_service_route?("GET", ["api", "control", "v1", "agents"]), do: true

  defp site_to_service_route?(method, ["api", "control", "v1", "sites"])
       when method in ["GET", "POST"],
       do: true

  defp site_to_service_route?(method, ["api", "control", "v1", "sites", _id])
       when method in ["GET", "PATCH", "DELETE"],
       do: true

  defp site_to_service_route?("POST", ["api", "control", "v1", "sites", _id, "proof"]), do: true

  defp site_to_service_route?(method, ["api", "control", "v1", "sites", _id, "keys"])
       when method in ["GET", "POST"],
       do: true

  defp site_to_service_route?("DELETE", ["api", "control", "v1", "sites", _id, "keys", _key_id]),
    do: true

  defp site_to_service_route?(method, ["api", "control", "v1", "sites", _id, "blocked-agents"])
       when method in ["GET", "POST"],
       do: true

  defp site_to_service_route?(
         "DELETE",
         ["api", "control", "v1", "sites", _id, "blocked-agents", _block_id]
       ),
       do: true

  defp site_to_service_route?("GET", ["api", "control", "v1", "sites", _id, "events"]), do: true
  defp site_to_service_route?("GET", ["api", "control", "v1", "sites", _id, "agents"]), do: true
  defp site_to_service_route?("GET", ["api", "control", "v1", "sites", _id, "stats"]), do: true

  defp site_to_service_route?("POST", ["api", "control", "v1", "billing", action])
       when action in ["checkout", "portal"],
       do: true

  defp site_to_service_route?("GET", ["api", "control", "v1", "billing", "invoices"]), do: true
  defp site_to_service_route?(_method, _path_info), do: false

  defp ban_remaining(key, now) do
    case :ets.lookup(@table, {:ban, key}) do
      [{_, until}] when until > now -> until - now
      _ -> 0
    end
  end

  defp add_strike(kind, key, now) do
    bucket = Integer.floor_div(now, @window_seconds)
    entry_key = {kind, key, bucket}

    if at_capacity?() and not :ets.member(@table, entry_key) do
      Store.request_prune()
      :at_cap
    else
      expires_at = now + @window_seconds * 2

      :ets.update_counter(
        @table,
        entry_key,
        {2, 1},
        {entry_key, 0, expires_at}
      )
    end
  end

  defp ban(key, now) do
    entry_key = {:ban, key}

    if at_capacity?() and not :ets.member(@table, entry_key) do
      Store.request_prune()
    else
      :ets.insert(@table, {entry_key, now + @ban_seconds})
    end

    :ok
  end

  defp at_capacity? do
    max_entries =
      Application.get_env(:siwa_server, :scanner_tarpit_max_entries, @default_max_entries)

    :ets.info(@table, :size) >= max_entries
  end

  defp reject_429(conn, retry_after) do
    body =
      Jason.encode!(%{
        error: %{
          code: "rate_limited",
          message: "Too many invalid requests. Please retry later.",
          retry_after_seconds: retry_after
        }
      })

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(429, body)
    |> halt()
  end

  defp reject_400(conn) do
    body =
      Jason.encode!(%{
        error: %{
          code: "malformed_utf8",
          message: "Malformed UTF-8 in request path, query, or SIWA headers."
        }
      })

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(400, body)
    |> halt()
  end

  defp reject_404(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(404, ~s({"error":{"code":"not_found","message":"Not found"}}))
    |> halt()
  end

  defp emit_blocked(reason) do
    :telemetry.execute([:siwa_server, :scanner_tarpit, :blocked], %{count: 1}, %{reason: reason})
  end

  defp client_key(conn) do
    address = if @behind_fly_proxy, do: fly_client_ip(conn), else: conn.remote_ip
    raw = address |> normalized() |> :inet.ntoa() |> to_string()
    :crypto.hash(:sha256, raw) |> binary_part(0, 16)
  end

  defp fly_client_ip(conn) do
    with [value] <- get_req_header(conn, "fly-client-ip"),
         {:ok, address} <- value |> :binary.bin_to_list() |> :inet.parse_strict_address() do
      address
    else
      _ -> conn.remote_ip
    end
  end

  defp normalized({_, _, _, _} = ipv4), do: ipv4

  defp normalized({0, 0, 0, 0, 0, embedding, high, low}) when embedding in [0, 0xFFFF] do
    <<a, b, c, d>> = <<high::16, low::16>>
    {a, b, c, d}
  end

  defp normalized({a, b, c, d, _, _, _, _}), do: {a, b, c, d, 0, 0, 0, 0}
end
