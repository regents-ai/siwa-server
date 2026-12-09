defmodule SiwaServer.Billing.WebhookQuarantine do
  @moduledoc """
  Holds inbound Stripe webhooks that failed signature verification so rotating
  `STRIPE_WHSEC` never silently drops real billing events, and replays either
  quarantined payloads or discarded `SiwaServer.Billing.NoticeWorker` Oban jobs.

  To prevent unauthenticated storage DoS, `quarantine/4` only keeps requests
  that carry a bounded raw body (`1..65_536` bytes) and a syntactically valid
  `Stripe-Signature` header (`t=<int>,v1=<64-hex>`), deduplicates identical
  `(source, signature, body)` payloads by SHA-256, caps pending rows per source
  at 500 in one atomic SQL statement, and prunes rows older than 14 days from
  `SiwaServer.Billing.SweepWorker`. Neither raw payloads nor signature headers
  are ever logged.

  On replay (`replay_quarantine/1`), each pending row is re-verified against the
  configured webhook secret using the row's original `received_at` timestamp for
  the 5-minute tolerance window, then handed through `SiwaServer.Billing.Notice.record/1`
  in the same transaction that stamps `replayed_at`—so duplicates Stripe already
  redelivered remain idempotent no-ops.
  """

  import Ecto.Query

  alias SiwaServer.Billing.Notice
  alias SiwaServer.{Config, Repo}

  @max_body_bytes 65_536
  @max_pending 500
  @default_limit 100
  @max_limit 1_000
  @prune_days 14
  @notice_worker "SiwaServer.Billing.NoticeWorker"

  @type quarantine_outcome :: :stored | :duplicate | :cap_reached | :ignored

  @doc """
  Stores a failed inbound webhook payload for later replay when it looks like a
  plausible signed delivery and the source's pending quarantine is below cap.
  Never raises on transient database errors so the caller's HTTP 400 stays intact.
  """
  @spec quarantine(String.t(), binary() | nil, [String.t()], keyword()) ::
          {:ok, quarantine_outcome()} | {:error, :unavailable}
  def quarantine(source, raw_body, headers, opts \\ [])

  def quarantine(source, raw_body, [signature_header], opts)
      when is_binary(source) and is_binary(raw_body) and
             byte_size(raw_body) in 1..@max_body_bytes do
    now = Keyword.get(opts, :now, System.os_time(:second))

    if Notice.well_formed_signature?(signature_header, now) and
         Notice.actionable_payload?(raw_body) do
      reason = Keyword.get(opts, :reason, "signature_invalid")
      max_pending = Keyword.get(opts, :max_pending, @max_pending)
      digest = :crypto.hash(:sha256, signature_header <> "\n" <> raw_body)
      id = Ecto.UUID.bingenerate()

      insert_quarantine(id, source, digest, signature_header, raw_body, reason, max_pending)
    else
      emit_quarantine(source, :ignored)
      {:ok, :ignored}
    end
  end

  def quarantine(source, _raw_body, _headers, _opts) when is_binary(source) do
    emit_quarantine(source, :ignored)
    {:ok, :ignored}
  end

  defp insert_quarantine(id, source, digest, signature_header, raw_body, reason, max_pending) do
    case Repo.query(
           """
           INSERT INTO webhook_quarantine
             (id, source, body_sha256, signature_header, raw_body, reason, received_at)
           SELECT $1, $2, $3, $4, $5, $6, now()
           WHERE (
             SELECT count(*)
             FROM webhook_quarantine
             WHERE source = $2 AND replayed_at IS NULL
           ) < $7
           ON CONFLICT (source, body_sha256) DO NOTHING
           """,
           [id, source, digest, signature_header, raw_body, reason, max_pending],
           log: false
         ) do
      {:ok, %{num_rows: 1}} ->
        emit_quarantine(source, :stored)
        {:ok, :stored}

      {:ok, %{num_rows: 0}} ->
        outcome = if digest_exists?(source, digest), do: :duplicate, else: :cap_reached
        emit_quarantine(source, outcome)
        {:ok, outcome}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
    Postgrex.Error -> {:error, :unavailable}
  end

  defp digest_exists?(source, digest) do
    Repo.exists?(
      from q in "webhook_quarantine",
        where: q.source == ^source and q.body_sha256 == ^digest
    )
  end

  @doc """
  Re-verifies pending quarantined webhooks against the current webhook secret
  (using each row's original `received_at` for the 5-minute window) and records
  verified events through `SiwaServer.Billing.Notice.record/1`.
  """
  @spec replay_quarantine(keyword()) ::
          {:ok,
           %{
             checked: non_neg_integer(),
             replayed: non_neg_integer(),
             recorded: non_neg_integer(),
             repeats: non_neg_integer(),
             ignored: non_neg_integer(),
             still_invalid: non_neg_integer(),
             invalid_json: non_neg_integer(),
             dry_run: boolean()
           }}
          | {:error, :billing_not_configured}
  def replay_quarantine(opts \\ []) do
    with {:ok, secret} <- resolve_secret(opts) do
      source = Keyword.get(opts, :source, "stripe")
      limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))
      dry_run = Keyword.get(opts, :dry_run, false)

      rows =
        Repo.all(
          from q in "webhook_quarantine",
            where: q.source == ^source and is_nil(q.replayed_at),
            order_by: [asc: q.received_at, asc: q.id],
            limit: ^limit,
            select: %{
              id: q.id,
              signature_header: q.signature_header,
              raw_body: q.raw_body,
              received_at: q.received_at
            }
        )

      init = %{
        checked: 0,
        replayed: 0,
        recorded: 0,
        repeats: 0,
        ignored: 0,
        still_invalid: 0,
        invalid_json: 0,
        dry_run: dry_run
      }

      summary = Enum.reduce(rows, init, &replay_row(&1, &2, secret, dry_run))

      if not dry_run and summary.replayed > 0 do
        :telemetry.execute(
          [:siwa_server, :billing, :webhook_replayed],
          %{count: summary.replayed},
          %{kind: :quarantine}
        )
      end

      {:ok, summary}
    end
  end

  defp replay_row(row, acc, secret, dry_run) do
    acc = Map.update!(acc, :checked, &(&1 + 1))

    with :ok <-
           Notice.verify(
             row.raw_body,
             [row.signature_header],
             secret,
             DateTime.to_unix(row.received_at)
           ),
         {:ok, payload} when is_map(payload) <- Jason.decode(row.raw_body) do
      apply_replay(row.id, payload, acc, dry_run)
    else
      :error ->
        Map.update!(acc, :still_invalid, &(&1 + 1))

      _bad_json ->
        Map.update!(acc, :invalid_json, &(&1 + 1))
    end
  end

  defp apply_replay(_id, _payload, acc, true), do: Map.update!(acc, :replayed, &(&1 + 1))

  defp apply_replay(id, payload, acc, false) do
    {:ok, outcome} =
      Repo.transact(fn ->
        case Repo.update_all(
               from(q in "webhook_quarantine", where: q.id == ^id and is_nil(q.replayed_at)),
               set: [replayed_at: DateTime.utc_now()]
             ) do
          {1, _rows} -> Notice.record(payload)
          {0, _rows} -> {:ok, :already_replayed}
        end
      end)

    case outcome do
      :recorded -> acc |> inc(:replayed) |> inc(:recorded)
      :repeat -> acc |> inc(:replayed) |> inc(:repeats)
      :ignored -> acc |> inc(:replayed) |> inc(:ignored)
      :already_replayed -> acc
    end
  end

  @doc """
  Retries dead-lettered `SiwaServer.Billing.NoticeWorker` Oban jobs (`discarded`,
  and optionally `cancelled` when `include_cancelled: true`), bounded by `limit`.
  """
  @spec replay_dead_letters(keyword()) ::
          {:ok, %{matched: non_neg_integer(), retried: non_neg_integer(), dry_run: boolean()}}
  def replay_dead_letters(opts \\ []) do
    worker = Keyword.get(opts, :worker, @notice_worker)
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))
    dry_run = Keyword.get(opts, :dry_run, false)
    oban_name = Keyword.get(opts, :oban, Oban)

    states =
      if Keyword.get(opts, :include_cancelled, false),
        do: ["discarded", "cancelled"],
        else: ["discarded"]

    base =
      from j in Oban.Job,
        where: j.worker == ^worker and j.state in ^states,
        order_by: [asc: j.id],
        limit: ^limit,
        select: j.id

    query =
      case Keyword.get(opts, :since) do
        %DateTime{} = since ->
          where(
            base,
            [j],
            coalesce(j.discarded_at, coalesce(j.cancelled_at, j.inserted_at)) >= ^since
          )

        _none ->
          base
      end

    ids = Repo.all(query)

    if dry_run or ids == [] do
      {:ok, %{matched: length(ids), retried: 0, dry_run: dry_run}}
    else
      {:ok, retried} = Oban.retry_all_jobs(oban_name, where(Oban.Job, [j], j.id in ^ids))

      if retried > 0 do
        :telemetry.execute(
          [:siwa_server, :billing, :webhook_replayed],
          %{count: retried},
          %{kind: :dead_letter}
        )
      end

      {:ok, %{matched: length(ids), retried: retried, dry_run: false}}
    end
  end

  @doc "Deletes quarantined webhook rows older than `days` (default 14)."
  @spec prune(pos_integer()) :: {non_neg_integer(), nil}
  def prune(days \\ @prune_days) when is_integer(days) and days > 0 do
    Repo.delete_all(
      from q in "webhook_quarantine",
        where: q.received_at < fragment("now() - make_interval(days => ?)", ^days)
    )
  end

  defp resolve_secret(opts) do
    case Keyword.get(opts, :secret) do
      secret when is_binary(secret) and secret != "" ->
        {:ok, secret}

      _none ->
        case Config.stripe() do
          {:ok, %{webhook_secret: secret}} -> {:ok, secret}
          :error -> {:error, :billing_not_configured}
        end
    end
  end

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  defp clamp_limit(_other), do: @default_limit

  defp inc(map, key), do: Map.update!(map, key, &(&1 + 1))

  defp emit_quarantine(source, outcome) do
    :telemetry.execute(
      [:siwa_server, :billing, :webhook_quarantined],
      %{count: 1},
      %{source: source, outcome: outcome}
    )
  end
end
