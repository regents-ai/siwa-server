defmodule SiwaServerWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  alias SiwaServer.Billing.AgentCache
  alias SiwaServer.RateLimiter
  alias SiwaServerWeb.Plugs.ScannerTarpit

  @request_duration_buckets [0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0]
  @query_duration_buckets [0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0]

  def prometheus_reporter,
    do: Application.fetch_env!(:siwa_server, __MODULE__)[:prometheus_reporter]

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    _previous = :erlang.system_flag(:scheduler_wall_time, true)

    children = [
      {TelemetryMetricsPrometheus.Core,
       metrics: prometheus_metrics(), name: prometheus_reporter(), start_async: false},
      {:telemetry_poller,
       measurements: [{__MODULE__, :observe_runtime_stats, []}], period: 10_000}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp prometheus_metrics do
    [
      counter("siwa_server.phoenix.requests.total",
        event_name: [:phoenix, :router_dispatch, :stop],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:route],
        tag_values: &route_tag_values/1,
        description: "The total number of completed HTTP requests"
      ),
      counter("siwa_server.phoenix.request_exceptions.total",
        event_name: [:phoenix, :router_dispatch, :exception],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:route],
        tag_values: &route_tag_values/1,
        description: "The total number of HTTP requests that raised an exception"
      ),
      counter("siwa_server.scanner_tarpit.blocked.total",
        event_name: [:siwa_server, :scanner_tarpit, :blocked],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:reason],
        description: "Requests refused or shed by the ETS edge scanner tarpit"
      ),
      distribution("siwa_server.phoenix.request.duration.seconds",
        event_name: [:phoenix, :router_dispatch, :stop],
        measurement: :duration,
        tags: [:route],
        tag_values: &route_tag_values/1,
        unit: {:native, :second},
        reporter_options: [buckets: @request_duration_buckets],
        description: "The HTTP request duration in seconds"
      ),
      counter("siwa_server.repo.queries.total",
        event_name: [:siwa_server, :repo, :query],
        measurement: fn _measurements, _metadata -> 1 end,
        description: "The total number of database queries"
      ),
      distribution("siwa_server.repo.query.duration.seconds",
        event_name: [:siwa_server, :repo, :query],
        measurement: :total_time,
        unit: {:native, :second},
        reporter_options: [buckets: @query_duration_buckets],
        description: "The total database query duration in seconds"
      ),
      counter("siwa_server.ethereum.rpc.calls.total",
        event_name: [:siwa_server, :ethereum, :rpc, :stop],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:operation, :result],
        description: "The total number of Ethereum RPC operations"
      ),
      distribution("siwa_server.ethereum.rpc.duration.seconds",
        event_name: [:siwa_server, :ethereum, :rpc, :stop],
        measurement: :duration,
        tags: [:operation, :result],
        unit: {:native, :second},
        reporter_options: [buckets: @request_duration_buckets],
        description: "Ethereum RPC operation duration in seconds"
      ),
      distribution("siwa_server.hello_card.pairing.duration.seconds",
        event_name: [:siwa_server, :hello_card, :pairing, :stop],
        measurement: :duration,
        tags: [:audience, :result],
        unit: {:native, :second},
        reporter_options: [buckets: @request_duration_buckets],
        description: "Hello card pairing reads from a site, by site and what it said"
      ),
      counter("siwa_server.siwa.http_verify.mode.total",
        event_name: [:siwa_server, :siwa, :http_verify, :mode],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:mode, :audience],
        description:
          "Verified HTTP request checks split by keyed (server key) vs legacy keyless mode"
      ),
      counter("siwa_server.siwa.activity.reads.total",
        event_name: [:siwa_server, :siwa, :activity, :read],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:reader],
        description:
          "Activity reads by the site whose key was presented, or missing_key/invalid_key when refused"
      ),
      counter("siwa_server.siwa.hosted.requests.total",
        event_name: [:siwa_server, :siwa, :hosted, :request],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:site],
        description:
          "Hosted signing requests by the site whose key was presented, or missing_key/invalid_key when refused"
      ),
      counter("siwa_server.siwa.activity.count.failures.total",
        event_name: [:siwa_server, :siwa, :activity, :count_failed],
        measurement: fn _measurements, _metadata -> 1 end,
        description: "Verified requests whose daily count could not be written"
      ),
      counter("siwa_server.billing.check_failures.total",
        event_name: [:siwa_server, :billing, :check_failed],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:check],
        description:
          "Billing checks that found Stripe disagreeing with the ledger, or a customer with two running subscriptions"
      ),
      sum("siwa_server.billing.webhook_quarantined.total",
        event_name: [:siwa_server, :billing, :webhook_quarantined],
        measurement: :count,
        tags: [:source, :outcome],
        description:
          "Inbound billing webhooks routed through signature-failure quarantine, by source and outcome"
      ),
      sum("siwa_server.billing.webhook_replayed.total",
        event_name: [:siwa_server, :billing, :webhook_replayed],
        measurement: :count,
        tags: [:kind],
        description: "Quarantined or dead-lettered billing webhooks replayed by an operator"
      ),
      counter("siwa_server.siwa.cleanup.runs.total",
        event_name: [:siwa_server, :siwa, :cleanup],
        measurement: fn _measurements, _metadata -> 1 end,
        tags: [:result],
        description: "The total number of SIWA cleanup runs"
      ),
      sum("siwa_server.siwa.cleanup.nonces.deleted.total",
        event_name: [:siwa_server, :siwa, :cleanup],
        measurement: :nonce_count,
        description: "The total number of expired SIWA nonces removed"
      ),
      sum("siwa_server.siwa.cleanup.replays.deleted.total",
        event_name: [:siwa_server, :siwa, :cleanup],
        measurement: :replay_count,
        description: "The total number of expired SIWA replay records removed"
      ),
      distribution("siwa_server.siwa.cleanup.duration.seconds",
        event_name: [:siwa_server, :siwa, :cleanup],
        measurement: :duration,
        tags: [:result],
        unit: {:native, :second},
        reporter_options: [buckets: @query_duration_buckets],
        description: "SIWA cleanup duration in seconds"
      ),
      last_value("siwa_server.vm.memory.total.bytes",
        event_name: [:vm, :memory],
        measurement: :total,
        unit: :byte,
        description: "The total BEAM memory footprint in bytes"
      ),
      last_value("siwa_server.vm.system.atom_count",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :atom_count,
        description: "The current number of loaded atoms"
      ),
      last_value("siwa_server.vm.system.ets_count",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :ets_count,
        description: "The current number of ETS tables"
      ),
      last_value("siwa_server.vm.system.port_count",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :port_count,
        description: "The current number of open ports"
      ),
      sum("siwa_server.telemetry_buffer.flushed.items.total",
        event_name: [:siwa_server, :telemetry_buffer, :flushed],
        measurement: :items,
        description: "Total telemetry items coalesced and flushed to PostgreSQL"
      ),
      sum("siwa_server.telemetry_buffer.dropped.total",
        event_name: [:siwa_server, :telemetry_buffer, :dropped],
        measurement: :count,
        description: "Telemetry items shed because TelemetryBuffer reached its safety cap"
      ),
      last_value("siwa_server.scanner_tarpit.entries",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :scanner_tarpit_entries,
        description: "Current number of ETS entries tracked by the edge scanner tarpit"
      ),
      last_value("siwa_server.rate_limiter.entries",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :rate_limiter_entries,
        description: "Current number of ETS entries tracked by the hot-path rate limiter"
      ),
      last_value("siwa_server.billing.agent_cache.entries",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :billing_agent_cache_entries,
        description: "Current number of per-period active agents cached in ETS"
      ),
      last_value("siwa_server.vm.system.process_count",
        event_name: [:siwa_server, :vm, :system_counts],
        measurement: :process_count,
        description: "The current number of running processes"
      )
    ]
  end

  def observe_runtime_stats do
    :telemetry.execute(
      [:siwa_server, :vm, :system_counts],
      %{
        atom_count: :erlang.system_info(:atom_count),
        ets_count: :erlang.system_info(:ets_count),
        port_count: :erlang.system_info(:port_count),
        process_count: :erlang.system_info(:process_count),
        scanner_tarpit_entries: ScannerTarpit.size(),
        rate_limiter_entries: RateLimiter.size(),
        billing_agent_cache_entries: AgentCache.size()
      },
      %{}
    )
  end

  defp route_tag_values(metadata) do
    %{route: metadata[:route] || "unmatched"}
  end
end
