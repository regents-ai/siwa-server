defmodule SiwaServer.Customers.SiteVerificationEvent do
  @moduledoc """
  Recent verification attempts recorded per customer site for the SIWA Console
  Live Request Inspector. Query strings and request bodies are never stored.
  Rows are pruned automatically after 7 days by `SiwaServer.Siwa.CleanupWorker`.
  """

  use Ecto.Schema

  import Ecto.Query

  alias SiwaServer.Customers.Site
  alias SiwaServer.Repo

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @retention_days 7
  @max_path_bytes 256
  @max_method_bytes 16
  @max_authority_bytes 255
  @max_error_code_bytes 80

  schema "site_verification_events" do
    belongs_to :site, Site
    field :outcome, Ecto.Enum, values: [:verified, :refused]
    field :http_status, :integer
    field :error_code, :string
    field :method, :string
    field :path, :string
    field :authority, :string
    field :subject, :string
    field :effective_policy, :string
    field :has_agent_book, :boolean, default: false
    field :has_erc8004, :boolean, default: false
    field :agent_book_human_id, :string
    field :erc8004_agent_id, :string
    field :hello_card_paired_on, :string
    field :hello_card_name, :string
    field :hello_card_person, :string
    field :latency_ms, :integer, default: 0
    field :inserted_at, :utc_datetime_usec
  end

  @doc """
  Best-effort insert of one verification attempt for a site. Never raises on
  transient DB errors so observability can never block live verification.
  """
  @spec record(map()) :: :ok
  def record(attrs) when is_map(attrs) do
    record_batch([attrs])
  end

  @doc """
  Best-effort multi-row insert of buffered verification events in one query.
  Never raises on transient DB errors.
  """
  @spec record_batch([map()]) :: :ok
  def record_batch([]), do: :ok

  def record_batch(list) when is_list(list) do
    rows = Enum.map(list, &build_row/1)
    Repo.insert_all(__MODULE__, rows, log: false)
    :ok
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> :ok
  end

  defp build_row(attrs) do
    now = Map.get(attrs, :inserted_at) || DateTime.utc_now()

    %{
      id: Ecto.UUID.generate(),
      site_id: Map.fetch!(attrs, :site_id),
      outcome: Map.fetch!(attrs, :outcome),
      http_status: Map.fetch!(attrs, :http_status),
      error_code: truncate(attrs[:error_code], @max_error_code_bytes),
      method: truncate(attrs[:method] || "UNKNOWN", @max_method_bytes),
      path: sanitize_path(attrs[:path]),
      authority: truncate(attrs[:authority], @max_authority_bytes),
      subject: attrs[:subject],
      effective_policy: attrs[:effective_policy],
      has_agent_book: to_bool(attrs[:has_agent_book]),
      has_erc8004: to_bool(attrs[:has_erc8004]),
      agent_book_human_id: truncate(attrs[:agent_book_human_id], 128),
      erc8004_agent_id: truncate(attrs[:erc8004_agent_id], 128),
      hello_card_paired_on: truncate(attrs[:hello_card_paired_on], 80),
      hello_card_name: truncate(attrs[:hello_card_name], 200),
      hello_card_person: truncate(attrs[:hello_card_person], 200),
      latency_ms: max(attrs[:latency_ms] || 0, 0),
      inserted_at: now
    }
  end

  @doc "Lists the most recent `limit` verification events for `site_id`."
  @spec recent_for_site(String.t(), pos_integer()) :: [t()]
  def recent_for_site(site_id, limit) do
    from(e in __MODULE__,
      where: e.site_id == ^site_id,
      order_by: [desc: e.inserted_at, desc: e.id],
      limit: ^limit
    )
    |> Repo.all(log: false)
  end

  @doc "Deletes up to `limit` verification events older than #{@retention_days} days."
  # Fixed SQL with bound parameters, matching CleanupWorker's batch pattern.
  # sobelow_skip ["SQL.Query"]
  @spec cleanup_expired(pos_integer()) :: {:ok, non_neg_integer()} | {:error, Exception.t()}
  def cleanup_expired(limit) when is_integer(limit) and limit > 0 do
    case Repo.query(
           """
           DELETE FROM site_verification_events
           WHERE id IN (
             SELECT id
             FROM site_verification_events
             WHERE inserted_at < (statement_timestamp() AT TIME ZONE 'UTC') - make_interval(days => $2)
             ORDER BY inserted_at
             LIMIT $1
           )
           """,
           [limit, @retention_days],
           log: false
         ) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sanitize_path(path) when is_binary(path) do
    path
    |> String.split("?", parts: 2)
    |> hd()
    |> truncate(@max_path_bytes)
    |> case do
      "" -> "/"
      clean -> clean
    end
  end

  defp sanitize_path(_), do: "/"

  defp truncate(nil, _max), do: nil

  defp truncate(value, max) when is_binary(value) do
    value
    |> String.trim()
    |> String.slice(0, max)
  end

  defp truncate(_other, _max), do: nil

  defp to_bool(true), do: true
  defp to_bool(_), do: false
end
