defmodule Mix.Tasks.SiwaServer.ReplayWebhooks do
  @moduledoc """
  Replays quarantined inbound Stripe webhooks (after fixing a rotated
  `STRIPE_WHSEC`) and/or dead-lettered (`discarded`) `SiwaServer.Billing.NoticeWorker`
  Oban jobs.

      mix siwa_server.replay_webhooks --dry-run
      mix siwa_server.replay_webhooks --mode quarantine
      mix siwa_server.replay_webhooks --mode dlq --limit 200 --include-cancelled

  On a Fly deployment, run the same operation via `SiwaServer.Release.replay_webhooks/1`:

      /app/bin/siwa_server eval 'SiwaServer.Release.replay_webhooks(mode: :all, dry_run: true)'
  """

  use Mix.Task

  alias SiwaServer.Billing.WebhookQuarantine

  @shortdoc "Replays quarantined Stripe webhooks and dead-lettered NoticeWorker Oban jobs"
  @requirements ["app.config"]

  @switches [
    mode: :string,
    limit: :integer,
    dry_run: :boolean,
    include_cancelled: :boolean,
    source: :string
  ]

  @impl Mix.Task
  def run(args) do
    {parsed, rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] or rest != [] do
      Mix.raise(
        "Usage: mix siwa_server.replay_webhooks [--mode all|quarantine|dlq] [--limit N] [--dry-run] [--include-cancelled] [--source stripe]"
      )
    end

    mode = parse_mode!(Keyword.get(parsed, :mode, "all"))
    opts = Keyword.put(parsed, :mode, mode)

    {:ok, result, _apps} =
      Ecto.Migrator.with_repo(SiwaServer.Repo, fn _repo ->
        with_idle_oban(fn ->
          %{
            quarantine:
              if(mode in [:all, :quarantine],
                do: WebhookQuarantine.replay_quarantine(opts),
                else: :skipped
              ),
            dead_letters:
              if(mode in [:all, :dlq],
                do: WebhookQuarantine.replay_dead_letters(opts),
                else: :skipped
              )
          }
        end)
      end)

    Mix.shell().info(format_result(result))
  end

  defp parse_mode!("all"), do: :all
  defp parse_mode!("quarantine"), do: :quarantine
  defp parse_mode!("dlq"), do: :dlq

  defp parse_mode!(other),
    do: Mix.raise("Unknown --mode #{inspect(other)}; use all, quarantine, or dlq")

  defp with_idle_oban(fun) do
    {:ok, _started} = Application.ensure_all_started(:oban)

    case Oban.Registry.whereis(Oban) do
      pid when is_pid(pid) ->
        fun.()

      nil ->
        oban_opts =
          :siwa_server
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

  defp format_result(%{quarantine: q, dead_letters: d}) do
    """
    quarantine:   #{inspect(q)}
    dead_letters: #{inspect(d)}
    """
    |> String.trim()
  end
end
