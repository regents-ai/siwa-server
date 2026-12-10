defmodule SiwaServer.Customers.SiteAgent do
  @moduledoc """
  Per-site agent roster summarizing each agent that has authenticated (or attempted
  authentication) against a customer's site: first/last seen timestamps, verified
  and refused request counts, latest PQ policy, World AgentBook humanId, Base
  ERC-8004 listing, and verified Hello Card pairing metadata.

  All writes are best-effort so observability faults can never fail live verification.
  """

  use Ecto.Schema

  import Ecto.Query

  alias SiwaServer.Customers.Site
  alias SiwaServer.Repo

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  schema "site_agents" do
    belongs_to :site, Site
    field :subject, :string
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :verified_requests, :integer, default: 0
    field :refused_requests, :integer, default: 0
    field :effective_policy, :string, default: "ecc_only"
    field :pq_key_id, :string
    field :agent_book_human_id, :string
    field :agent_book_agent_count, :integer
    field :erc8004_agent_id, :string
    field :erc8004_profile_url, :string
    field :hello_card_paired_on, :string
    field :hello_card_name, :string
    field :hello_card_person, :string
  end

  @doc "Best-effort upsert of a verified request for `(site_id, subject)`."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_verified(String.t(), map()) :: :ok
  def record_verified(site_id, attrs) when is_binary(site_id) and is_map(attrs) do
    now = DateTime.utc_now()
    {:ok, bin_site_id} = Ecto.UUID.dump(site_id)
    {:ok, bin_id} = Ecto.UUID.dump(Ecto.UUID.generate())

    params = [
      bin_id,
      bin_site_id,
      Map.fetch!(attrs, :subject),
      now,
      attrs[:effective_policy] || "ecc_only",
      attrs[:pq_key_id],
      map_field(attrs[:book], "humanId"),
      map_field(attrs[:book], "agentCount"),
      map_field(attrs[:registration], "agentId"),
      map_field(attrs[:registration], "profileUrl"),
      map_field(attrs[:hello_card], "pairedOn"),
      map_field(attrs[:hello_card], "name"),
      map_field(attrs[:hello_card], "person")
    ]

    Repo.query(
      """
      INSERT INTO site_agents (
        id, site_id, subject, first_seen_at, last_seen_at,
        verified_requests, refused_requests, effective_policy, pq_key_id,
        agent_book_human_id, agent_book_agent_count,
        erc8004_agent_id, erc8004_profile_url,
        hello_card_paired_on, hello_card_name, hello_card_person
      )
      VALUES ($1, $2, $3, $4, $4, 1, 0, $5, $6, $7, $8, $9, $10, $11, $12, $13)
      ON CONFLICT (site_id, subject) DO UPDATE SET
        last_seen_at = GREATEST(site_agents.last_seen_at, EXCLUDED.last_seen_at),
        verified_requests = site_agents.verified_requests + 1,
        effective_policy = EXCLUDED.effective_policy,
        pq_key_id = COALESCE(EXCLUDED.pq_key_id, site_agents.pq_key_id),
        agent_book_human_id = COALESCE(EXCLUDED.agent_book_human_id, site_agents.agent_book_human_id),
        agent_book_agent_count = COALESCE(EXCLUDED.agent_book_agent_count, site_agents.agent_book_agent_count),
        erc8004_agent_id = COALESCE(EXCLUDED.erc8004_agent_id, site_agents.erc8004_agent_id),
        erc8004_profile_url = COALESCE(EXCLUDED.erc8004_profile_url, site_agents.erc8004_profile_url),
        hello_card_paired_on = COALESCE(EXCLUDED.hello_card_paired_on, site_agents.hello_card_paired_on),
        hello_card_name = COALESCE(EXCLUDED.hello_card_name, site_agents.hello_card_name),
        hello_card_person = COALESCE(EXCLUDED.hello_card_person, site_agents.hello_card_person)
      """,
      params,
      log: false
    )

    :ok
  rescue
    _error in @database_faults -> :ok
  end

  @doc "Best-effort upsert of a refused attempt when a valid subject hint is known."
  # Fixed SQL with bound parameters.
  # sobelow_skip ["SQL.Query"]
  @spec record_refused(String.t(), String.t() | nil) :: :ok
  def record_refused(_site_id, nil), do: :ok

  def record_refused(site_id, subject) when is_binary(site_id) and is_binary(subject) do
    now = DateTime.utc_now()
    {:ok, bin_site_id} = Ecto.UUID.dump(site_id)
    {:ok, bin_id} = Ecto.UUID.dump(Ecto.UUID.generate())

    Repo.query(
      """
      INSERT INTO site_agents (
        id, site_id, subject, first_seen_at, last_seen_at,
        verified_requests, refused_requests, effective_policy
      )
      VALUES ($1, $2, $3, $4, $4, 0, 1, 'ecc_only')
      ON CONFLICT (site_id, subject) DO UPDATE SET
        last_seen_at = GREATEST(site_agents.last_seen_at, EXCLUDED.last_seen_at),
        refused_requests = site_agents.refused_requests + 1
      """,
      [bin_id, bin_site_id, subject, now],
      log: false
    )

    :ok
  rescue
    _error in @database_faults -> :ok
  end

  @doc "Lists up to `limit` agents for `site_id`, most recently active first."
  @spec list_for_site(String.t(), pos_integer()) :: [t()]
  def list_for_site(site_id, limit) do
    from(a in __MODULE__,
      where: a.site_id == ^site_id,
      order_by: [desc: a.last_seen_at, desc: a.id],
      limit: ^limit
    )
    |> Repo.all(log: false)
  end

  @doc """
  Aggregates per-subject telemetry across all sites of `customer_id` for the
  given `subjects` list, used to enrich the company-wide Overview agent roster.
  """
  @spec summaries_for_customer(String.t(), [String.t()]) :: %{String.t() => map()}
  def summaries_for_customer(_customer_id, []), do: %{}

  def summaries_for_customer(customer_id, subjects) when is_list(subjects) do
    rows =
      from(a in __MODULE__,
        join: s in Site,
        on: s.id == a.site_id,
        where: s.customer_id == ^customer_id and a.subject in ^subjects,
        order_by: [desc: a.last_seen_at]
      )
      |> Repo.all(log: false)

    rows
    |> Enum.group_by(& &1.subject)
    |> Map.new(fn {subject, list} ->
      latest = hd(list)

      {subject,
       %{
         last_seen_at: latest.last_seen_at,
         verified_requests: Enum.reduce(list, 0, &(&1.verified_requests + &2)),
         refused_requests: Enum.reduce(list, 0, &(&1.refused_requests + &2)),
         effective_policy: latest.effective_policy,
         pq_key_id: Enum.find_value(list, & &1.pq_key_id),
         agent_book_human_id: Enum.find_value(list, & &1.agent_book_human_id),
         agent_book_agent_count: Enum.find_value(list, & &1.agent_book_agent_count),
         erc8004_agent_id: Enum.find_value(list, & &1.erc8004_agent_id),
         erc8004_profile_url: Enum.find_value(list, & &1.erc8004_profile_url),
         hello_card_paired_on: Enum.find_value(list, & &1.hello_card_paired_on),
         hello_card_name: Enum.find_value(list, & &1.hello_card_name),
         hello_card_person: Enum.find_value(list, & &1.hello_card_person)
       }}
    end)
  rescue
    _error in @database_faults -> %{}
  end

  defp map_field(%{} = map, key), do: Map.get(map, key)
  defp map_field(_other, _key), do: nil
end
