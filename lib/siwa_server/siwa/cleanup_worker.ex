defmodule SiwaServer.Siwa.CleanupWorker do
  @moduledoc """
  Removes expired nonce, replay, activity and rate limit rows. Oban's cron queues it once a
  minute on the `cleanup` queue. Each kind is removed a batch at a time until a
  batch comes back short, at most 20 batches a run; what is left waits for
  the next minute. Each kind runs independently so one kind failing never skips
  the others that minute. Only one job exists at a time: a minute's job is
  dropped while an earlier one is still waiting or running.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias SiwaServer.Customers.{SiteDailyStat, SiteVerificationEvent}
  alias SiwaServer.PostQuantum.Credentials
  alias SiwaServer.RateLimiter
  alias SiwaServer.Siwa.{ActivityStore, Challenge, ReplayStore}

  @max_batches 20
  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    batch_size = Application.fetch_env!(:siwa_server, :siwa_cleanup)[:batch_size]

    with {:ok, _counts} <- cleanup_once(DateTime.utc_now(), batch_size), do: :ok
  end

  def cleanup_once(now, limit) do
    started_at = System.monotonic_time()

    tasks = [
      {:nonce_count, &Challenge.cleanup_expired/1},
      {:pq_challenge_count, &Credentials.cleanup_expired_challenges/1},
      {:replay_count, &ReplayStore.cleanup_expired/1},
      {:activity_count, &ActivityStore.cleanup_expired(now, &1)},
      {:rate_limit_count, &RateLimiter.cleanup_expired/1},
      {:site_event_count, &SiteVerificationEvent.cleanup_expired/1},
      {:site_daily_agent_count, &SiteDailyStat.cleanup_expired_daily_agents/1}
    ]

    {counts, errors} =
      Enum.reduce(tasks, {%{}, []}, fn {key, cleanup}, {counts_acc, errors_acc} ->
        case safe_drain(cleanup, limit) do
          {:ok, count} ->
            {Map.put(counts_acc, key, count), errors_acc}

          {:error, reason} ->
            Logger.warning("siwa cleanup failed kind=#{key} reason=#{inspect(reason)}")
            {Map.put(counts_acc, key, 0), [{key, reason} | errors_acc]}
        end
      end)

    result =
      case Enum.reverse(errors) do
        [] -> {:ok, counts}
        failed -> {:error, failed}
      end

    emit_cleanup_telemetry(counts, result, started_at)
    result
  end

  defp safe_drain(cleanup, limit) do
    drain(cleanup, limit)
  rescue
    error in @database_faults -> {:error, error.__struct__}
  end

  defp drain(cleanup, limit, batches \\ @max_batches, removed \\ 0)
  defp drain(_cleanup, _limit, 0, removed), do: {:ok, removed}

  defp drain(cleanup, limit, batches, removed) do
    case cleanup.(limit) do
      {:ok, count} when count < limit -> {:ok, removed + count}
      {:ok, count} -> drain(cleanup, limit, batches - 1, removed + count)
      {:error, reason} -> {:error, reason}
    end
  end

  defp emit_cleanup_telemetry(counts, result, started_at) do
    duration = System.monotonic_time() - started_at
    measurements = Map.put(counts, :duration, duration)

    metadata =
      case result do
        {:ok, _counts} -> %{result: :ok}
        {:error, reason} -> %{result: :error, reason: reason}
      end

    :telemetry.execute([:siwa_server, :siwa, :cleanup], measurements, metadata)
  end
end
