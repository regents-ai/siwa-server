defmodule SiwaServer.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Every outbound TLS connection trusts castore's list, not the operating
    # system's: castore drops a compromised root as soon as Mozilla does, which a
    # Debian image can lag by weeks. Req, Finch and Mint read this list through
    # `:public_key.cacerts_get/0`, so it is loaded before anything connects.
    :ok = :public_key.cacerts_load(CAStore.file_path())
    :ok = SiwaServer.RpcBulkhead.init()

    children =
      [
        SiwaServerWeb.Telemetry,
        SiwaServerWeb.Plugs.ScannerTarpit,
        SiwaServer.Repo,
        {Oban, Application.fetch_env!(:siwa_server, Oban)},
        {Finch,
         name: SiwaServer.Finch,
         pools: %{
           default: [
             conn_max_idle_time: 25_000,
             pool_max_idle_time: 60_000
           ]
         }},
        {Task.Supervisor, name: SiwaServer.TaskSupervisor},
        SiwaServer.Readiness,
        SiwaServer.DailyStats,
        {DNSCluster, query: Application.get_env(:siwa_server, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: SiwaServer.PubSub},
        SiwaServerWeb.Endpoint,
        metrics_child()
      ]
      |> Enum.reject(&is_nil/1)

    opts = [strategy: :one_for_one, name: SiwaServer.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SiwaServerWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Metrics are served beside the site, never by a release command or a task.
  defp metrics_child do
    if Phoenix.Endpoint.server?(:siwa_server, SiwaServerWeb.Endpoint),
      do: SiwaServerWeb.Metrics
  end
end
