defmodule SiwaServer.Release do
  @moduledoc false

  alias SiwaServer.Billing.WebhookQuarantine

  @app :siwa_server

  def migrate do
    load_app()

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _started, _apps} =
        Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  @doc """
  Replays quarantined Stripe webhooks and/or discarded `NoticeWorker` Oban jobs
  from a production release shell without starting HTTP listeners or queues:

      /app/bin/siwa_server eval 'SiwaServer.Release.replay_webhooks(mode: :all, dry_run: true)'
      /app/bin/siwa_server eval 'SiwaServer.Release.replay_webhooks(mode: :quarantine)'
      /app/bin/siwa_server eval 'SiwaServer.Release.replay_webhooks(mode: :dlq)'
  """
  def replay_webhooks(opts \\ []) do
    load_app()

    {:ok, result, _apps} =
      Ecto.Migrator.with_repo(SiwaServer.Repo, fn _repo ->
        with_idle_oban(fn -> run_replay(opts) end)
      end)

    IO.puts(inspect(result))
    result
  end

  defp run_replay(opts) do
    mode = Keyword.get(opts, :mode, :all)

    quarantine =
      if mode in [:all, :quarantine],
        do: WebhookQuarantine.replay_quarantine(opts),
        else: :skipped

    dlq =
      if mode in [:all, :dlq],
        do: WebhookQuarantine.replay_dead_letters(opts),
        else: :skipped

    %{quarantine: quarantine, dead_letters: dlq}
  end

  defp with_idle_oban(fun) do
    {:ok, _started} = Application.ensure_all_started(:oban)

    case Oban.Registry.whereis(Oban) do
      pid when is_pid(pid) ->
        fun.()

      nil ->
        oban_opts =
          @app
          |> Application.fetch_env!(Oban)
          |> Keyword.drop([:cron, :pruner, :lifeline])
          |> Keyword.merge(queues: false, plugins: false)

        {:ok, pid} = Oban.start_link(oban_opts)

        try do
          fun.()
        after
          Supervisor.stop(pid)
        end
    end
  end

  defp load_app do
    Application.load(@app)
  end
end
