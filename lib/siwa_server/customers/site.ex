defmodule SiwaServer.Customers.Site do
  @moduledoc """
  One of a customer's sites: its name, the audience its agents sign in for and
  the origins its requests come from.

  The audience follows the site-name rule (`SiwaServer.Config.site_name?/1`),
  is unique over every site ever made, archived ones included, and is never one
  `SIWA_WALLET_ORIGINS` names: those belong to the Regent sites already served.
  A site lists 1 to 10 origins, none twice. A `sandbox` site lists only local
  origins (`SiwaServer.Config.local_origin?/1`) and needs no proof that it
  controls them; a `production` site lists only public `https://` origins
  (`SiwaServer.Config.https_origin?/1`), and its origin proof is `unverified`
  when it is made and again whenever its origins change. The audience and the
  environment never change. An archived site is kept and hidden.

  A production site proves its origins with its token, which the database makes
  when the site is made, and which every one of its origins serves as its site
  file (`SiwaServer.Customers.check_site_proof/2`). The token is public: it only
  ties an origin to this site. Each check keeps its time; a failed one, the
  first origin it failed on and why; a passing one, when the origins were
  proven. Changing the origins clears all three, and the token stays. A sandbox
  site has a token too, and never uses it.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias SiwaServer.Config
  alias SiwaServer.Customers.Customer

  @type t :: %__MODULE__{}

  # The audiences this service signs its own challenges for (`SiwaServer.AgentBook`,
  # `SiwaServer.AgentRegistration`, `SiwaServer.Wall`); no site may take them.
  @service_audiences ~w(agent-book agent-link siwa-wall)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @proof_failures [
    :not_https,
    :address_not_allowed,
    :unreachable,
    :redirected,
    :not_found,
    :too_large,
    :wrong_token
  ]

  schema "sites" do
    belongs_to :customer, Customer
    field :name, :string
    field :audience, :string
    field :environment, Ecto.Enum, values: [:sandbox, :production]
    field :origins, {:array, :string}
    field :verified_origins, {:array, :string}, default: []
    field :origin_proof_results, :map, default: %{}
    field :origin_proof, Ecto.Enum, values: [:unverified, :verified]
    field :origin_proof_token, :string, read_after_writes: true
    field :origin_proof_checked_at, :utc_datetime
    field :origin_proof_verified_at, :utc_datetime
    field :origin_proof_failure, Ecto.Enum, values: @proof_failures
    field :origin_proof_failed_origin, :string
    field :require_pq_hybrid, :boolean, default: false
    field :require_agent_book, :boolean, default: false
    field :require_erc8004, :boolean, default: false
    field :archived_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  @doc "Origins currently authorized to serve traffic for `site`."
  @spec active_origins(t()) :: [String.t()]
  def active_origins(%__MODULE__{archived_at: archived}) when not is_nil(archived), do: []

  def active_origins(%__MODULE__{environment: :sandbox, origins: origins}) when is_list(origins),
    do: origins

  def active_origins(%__MODULE__{
        environment: :production,
        origins: origins,
        verified_origins: verified,
        origin_proof: proof
      })
      when is_list(origins) do
    cond do
      is_list(verified) and verified != [] ->
        Enum.filter(origins, &(&1 in verified))

      proof == :verified ->
        origins

      true ->
        []
    end
  end

  def active_origins(%__MODULE__{}), do: []

  @doc "Production origins awaiting `/.well-known/siwa-site.txt` verification."
  @spec pending_origins(t()) :: [String.t()]
  def pending_origins(%__MODULE__{environment: :sandbox}), do: []

  def pending_origins(%__MODULE__{origins: origins} = site) do
    active = active_origins(site)
    Enum.reject(origins, &(&1 in active))
  end

  @doc "A new site from its name, audience, environment and origins."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(site, params) do
    site
    |> cast(params, [
      :name,
      :audience,
      :environment,
      :origins,
      :require_pq_hybrid,
      :require_agent_book,
      :require_erc8004
    ])
    |> validate_required([:name, :audience, :environment, :origins])
    |> validate_change(:audience, &audience/2)
    |> unique_constraint(:audience)
    |> check_constraint(:environment, name: :environment_is_sandbox_or_production)
    |> validate_name_and_origins()
  end

  @doc "A new name, origins, or trust policies for a site."
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(site, params) do
    site
    |> cast(params, [
      :name,
      :origins,
      :require_pq_hybrid,
      :require_agent_book,
      :require_erc8004
    ])
    |> validate_required([:name, :origins])
    |> validate_name_and_origins()
  end

  defp validate_name_and_origins(changeset) do
    changeset
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name])
    |> validate_length(:name, max: 100, count: :codepoints)
    |> validate_length(:origins, min: 1, max: 10)
    |> validate_origins()
    |> check_constraint(:name, name: :name_length)
    |> check_constraint(:origins, name: :origins_count)
    |> check_constraint(:origins, name: :origins_distinct)
    |> unverified_when_origins_change()
  end

  defp audience(:audience, audience) do
    cond do
      not Config.site_name?(audience) ->
        [
          audience:
            "must be 1 to 64 lowercase letters, digits, - or _, starting with a letter or digit"
        ]

      audience in @service_audiences or Map.has_key?(Config.wallet_origins(), audience) ->
        [audience: "has already been taken"]

      true ->
        []
    end
  end

  # An environment that did not cast has its own error, and no origin rule.
  defp validate_origins(changeset) do
    case get_field(changeset, :environment) do
      nil -> changeset
      environment -> validate_change(changeset, :origins, &origins(environment, &1, &2))
    end
  end

  defp origins(environment, :origins, origins) do
    cond do
      Enum.uniq(origins) != origins -> [origins: "lists an origin twice"]
      Enum.all?(origins, origin_rule(environment)) -> []
      true -> [origins: origin_message(environment)]
    end
  end

  defp origin_rule(:production), do: &Config.https_origin?/1
  defp origin_rule(:sandbox), do: &Config.local_origin?/1

  defp origin_message(:production),
    do: "must each be https:// and a lowercase host, with nothing else"

  defp origin_message(:sandbox), do: "must each be http://localhost and a port, with nothing else"

  # Preserve proof for already-verified origins so adding, removing, or reordering
  # origins on a live production site never causes downtime on proven origins.
  defp unverified_when_origins_change(changeset) do
    if get_field(changeset, :environment) == :production and changed?(changeset, :origins) do
      new_origins = get_field(changeset, :origins) || []
      prev_verified = active_origins(changeset.data)
      kept_verified = Enum.filter(new_origins, &(&1 in prev_verified))

      prev_results = changeset.data.origin_proof_results || %{}
      kept_results = Map.take(prev_results, new_origins)
      all_verified? = new_origins != [] and kept_verified == new_origins

      base = [
        verified_origins: kept_verified,
        origin_proof_results: kept_results,
        origin_proof_failure: nil,
        origin_proof_failed_origin: nil
      ]

      if all_verified? do
        change(changeset, [origin_proof: :verified] ++ base)
      else
        change(
          changeset,
          [
            origin_proof: :unverified,
            origin_proof_checked_at:
              if(kept_verified == [], do: nil, else: changeset.data.origin_proof_checked_at),
            origin_proof_verified_at:
              if(kept_verified == [], do: nil, else: changeset.data.origin_proof_verified_at)
          ] ++ base
        )
      end
    else
      changeset
    end
  end
end
