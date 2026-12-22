defmodule SiwaServer.ControlPlane do
  @moduledoc """
  Control-plane boundary for the SIWA Console (`/api/control/v1`): customer
  accounts, sites, domain-ownership proofs, server keys, denylist rules,
  per-site observability reads, and Stripe billing checkout/portal/invoices.

  Every function scopes strictly to the verified Privy DID from
  `SiwaServerWeb.Plugs.ControlPerson`. Hot-path request verification never
  depends on this module — it uses `SiwaServer.VerifyPlane` instead.
  """

  import Ecto.Query

  alias SiwaServer.{Billing, RateLimiter, Repo}
  alias SiwaServer.Billing.{ActiveAgent, Invoices, Period, Subscription}
  alias SiwaServer.ControlPlane.SiteProof

  alias SiwaServer.Customers.{
    Customer,
    Site,
    SiteAgent,
    SiteBlockedAgent,
    SiteCredential,
    SiteDailyStat,
    SiteVerificationEvent
  }

  @max_keys 5
  @max_blocked_agents 1_000
  @default_events_limit 25
  @max_events_limit 100
  @default_site_agents_limit 50
  @max_site_agents_limit 100
  @default_stats_days 30
  @min_stats_days 7
  @max_stats_days 90

  @type did :: String.t()
  @type refusal ::
          {:error,
           {pos_integer(), String.t(), String.t()}
           | {429, String.t(), String.t(), pos_integer()}
           | Ecto.Changeset.t()}

  @doc "The person's customer, or nil."
  @spec customer(did()) :: Customer.t() | nil
  def customer(did), do: Repo.get_by(Customer, owner_did: did)

  @doc "The person's customer and its current billing period, each nil when there is none."
  @spec account(did()) :: %{customer: Customer.t() | nil, period: Period.t() | nil}
  def account(did) do
    customer = customer(did)
    %{customer: customer, period: customer && Billing.current_period(customer)}
  end

  @doc "Sets the customer's spend cap (`capCents`, null for none) and its current period's cap."
  @spec set_cap(did(), map()) :: {:ok, {Customer.t(), Period.t() | nil}} | refusal()
  def set_cap(did, params) do
    with {:ok, params} <- body(params, ~w(capCents)),
         {:ok, customer} <- fetch_customer(did),
         do: Billing.set_cap(customer, params)
  end

  @doc "The agents counted in the customer's current billing period, enriched with site summaries."
  @spec agents(did(), map()) ::
          {:ok, {[ActiveAgent.t()], %{String.t() => map()}, String.t() | nil}} | refusal()
  def agents(did, params) do
    with {:ok, params} <- query(params, ~w(after limit)),
         {:ok, customer} <- fetch_customer(did),
         {:ok, {rows, next}} <- Billing.agents(customer, params) do
      summaries = SiteAgent.summaries_for_customer(customer.id, Enum.map(rows, & &1.subject))
      {:ok, {rows, summaries, next}}
    end
  end

  @doc "Creates a Stripe Checkout URL subscribing the person's customer."
  @spec checkout(did(), map(), map()) :: {:ok, String.t()} | refusal()
  def checkout(did, params, stripe) do
    with {:ok, params} <- body(params, ~w(returnUrl)),
         {:ok, return_url} <- Subscription.return_url(params, stripe.portal_origins),
         {:ok, customer} <- fetch_customer(did),
         do: Subscription.checkout(customer, return_url, stripe.price_id)
  end

  @doc "Creates a Stripe Billing Portal URL for the person's customer."
  @spec portal(did(), map(), map()) :: {:ok, String.t()} | refusal()
  def portal(did, params, stripe) do
    with {:ok, params} <- body(params, ~w(returnUrl)),
         {:ok, return_url} <- Subscription.return_url(params, stripe.portal_origins),
         {:ok, customer} <- fetch_customer(did),
         do: Subscription.portal(customer, return_url)
  end

  @doc "Lists the customer's Stripe invoices, rate-limited to 30/min per customer."
  @spec invoices(did(), map()) :: {:ok, {[Invoices.invoice()], String.t() | nil}} | refusal()
  def invoices(did, params) do
    with {:ok, params} <- query(params, ~w(after limit)),
         {:ok, customer} <- fetch_customer(did),
         :ok <- allowance(:siwa_billing_invoices, customer.id),
         do: Invoices.list(customer, params)
  end

  @doc "Creates the person's paid customer record unless one already exists."
  @spec create_customer(did(), map()) :: {:ok, Customer.t()} | refusal()
  def create_customer(did, params) do
    with {:ok, params} <- body(params, ~w(name)) do
      %Customer{owner_did: did, kind: :paid}
      |> Customer.changeset(params)
      |> Repo.insert()
      |> case do
        {:error, %{errors: [owner_did: _taken]}} ->
          {:error, {409, "customer_exists", "this person already has a customer"}}

        inserted ->
          inserted
      end
    end
  end

  @doc "Renames the person's customer."
  @spec update_customer(did(), map()) :: {:ok, Customer.t()} | refusal()
  def update_customer(did, params) do
    with {:ok, params} <- body(params, ~w(name)),
         {:ok, customer} <- fetch_customer(did) do
      customer |> Customer.changeset(params) |> Repo.update()
    end
  end

  @doc "The customer's non-archived sites, oldest first."
  @spec list_sites(did()) :: {:ok, [Site.t()]} | refusal()
  def list_sites(did) do
    with {:ok, customer} <- fetch_customer(did) do
      {:ok,
       customer
       |> active_sites()
       |> order_by([s], asc: s.inserted_at, asc: s.id)
       |> Repo.all()}
    end
  end

  @doc "One of the customer's non-archived sites."
  @spec get_site(did(), String.t()) :: {:ok, Site.t()} | refusal()
  def get_site(did, id) do
    with {:ok, customer} <- fetch_customer(did), do: fetch_site(customer, id)
  end

  @doc "Adds a site to the customer."
  @spec create_site(did(), map()) :: {:ok, Site.t()} | refusal()
  def create_site(did, params) do
    with {:ok, params} <- body(params, ~w(name audience environment origins policies)),
         {:ok, flat} <- flatten_site_policies(params),
         {:ok, customer} <- fetch_customer(did) do
      %Site{customer_id: customer.id} |> Site.create_changeset(flat) |> Repo.insert()
    end
  end

  @doc "Renames a site, changes its origins, or updates its trust policies."
  @spec update_site(did(), String.t(), map()) :: {:ok, Site.t()} | refusal()
  def update_site(did, id, params) do
    with {:ok, params} <- body(params, ~w(name origins policies)),
         {:ok, flat} <- flatten_site_policies(params),
         {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, id) do
      site |> Site.update_changeset(flat) |> Repo.update()
    end
  end

  @doc "Probes a production site's pending origins via `/.well-known/siwa-site.txt`."
  @spec check_site_proof(did(), String.t()) :: {:ok, Site.t()} | refusal()
  def check_site_proof(did, id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, id),
         do: SiteProof.check(customer, site, &fetch_site/2)
  end

  @doc "Lists per-site blocked agent entries, newest first."
  @spec list_blocked_agents(did(), String.t()) :: {:ok, [SiteBlockedAgent.t()]} | refusal()
  def list_blocked_agents(did, site_id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id) do
      {:ok,
       Repo.all(
         from b in SiteBlockedAgent,
           where: b.site_id == ^site.id,
           order_by: [desc: b.inserted_at, desc: b.id]
       )}
    end
  end

  @doc "Blocks an agent subject or World AgentBook humanId on a site."
  @spec block_agent(did(), String.t(), map()) :: {:ok, SiteBlockedAgent.t()} | refusal()
  def block_agent(did, site_id, params) do
    with {:ok, params} <- body(params, ~w(kind value reason)),
         {:ok, customer} <- fetch_customer(did) do
      Repo.transact(fn -> insert_blocked_agent(customer, site_id, params) end)
    end
  end

  defp insert_blocked_agent(customer, site_id, params) do
    with {:ok, site} <- fetch_site(customer, site_id, lock: true),
         :ok <- room_for_blocked_agent(site) do
      %SiteBlockedAgent{site_id: site.id}
      |> SiteBlockedAgent.create_changeset(params)
      |> Repo.insert()
    end
  end

  @doc "Removes a blocked agent entry from a site."
  @spec unblock_agent(did(), String.t(), String.t()) :: {:ok, SiteBlockedAgent.t()} | refusal()
  def unblock_agent(did, site_id, block_id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id),
         {:ok, entry} <- fetch_blocked_agent(site, block_id) do
      Repo.delete(entry)
    end
  end

  @doc "Lists recent verification events recorded for a site (Live Request Inspector)."
  @spec list_site_events(did(), String.t(), map()) ::
          {:ok, [SiteVerificationEvent.t()]} | refusal()
  def list_site_events(did, site_id, params \\ %{}) do
    with {:ok, params} <- query(params, ~w(limit)),
         {:ok, limit} <- parse_events_limit(params["limit"]),
         {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id) do
      {:ok, SiteVerificationEvent.recent_for_site(site.id, limit)}
    end
  end

  @doc "Lists the rich per-agent roster for a site, most recently seen first."
  @spec list_site_agents(did(), String.t(), map()) :: {:ok, [SiteAgent.t()]} | refusal()
  def list_site_agents(did, site_id, params \\ %{}) do
    with {:ok, params} <- query(params, ~w(limit)),
         {:ok, limit} <-
           parse_bounded_int(
             params["limit"],
             @default_site_agents_limit,
             1,
             @max_site_agents_limit,
             "limit"
           ),
         {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id) do
      {:ok, SiteAgent.list_for_site(site.id, limit)}
    end
  end

  @doc "Returns daily verified/refused request and unique-agent time-series stats for a site."
  @spec site_stats(did(), String.t(), map()) :: {:ok, map()} | refusal()
  def site_stats(did, site_id, params \\ %{}) do
    with {:ok, params} <- query(params, ~w(days)),
         {:ok, days} <-
           parse_bounded_int(
             params["days"],
             @default_stats_days,
             @min_stats_days,
             @max_stats_days,
             "days"
           ),
         {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id) do
      {:ok, SiteDailyStat.series_for_site(site.id, days)}
    end
  end

  @doc "Archives a site so its keys stop working while reserving its audience."
  @spec archive_site(did(), String.t()) :: {:ok, Site.t()} | refusal()
  def archive_site(did, id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, id),
         :ok <- ensure_archivable(customer) do
      site |> Ecto.Changeset.change(archived_at: DateTime.utc_now(:second)) |> Repo.update()
    end
  end

  defp ensure_archivable(%Customer{kind: :internal}),
    do: {:error, {409, "site_protected", "internal customer sites cannot be archived"}}

  defp ensure_archivable(%Customer{}), do: :ok

  @doc "Lists a site's keys, revoked ones included, newest first."
  @spec list_keys(did(), String.t()) :: {:ok, [SiteCredential.t()]} | refusal()
  def list_keys(did, site_id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id) do
      {:ok,
       Repo.all(
         from k in SiteCredential,
           where: k.site_id == ^site.id,
           order_by: [desc: k.inserted_at, desc: k.id]
       )}
    end
  end

  @doc "Mints a new server key for a site (at most #{@max_keys} active keys)."
  @spec create_key(did(), String.t()) :: {:ok, {String.t(), SiteCredential.t()}} | refusal()
  def create_key(did, site_id) do
    with {:ok, customer} <- fetch_customer(did) do
      Repo.transact(fn -> insert_key(customer, site_id) end)
    end
  end

  defp insert_key(customer, site_id) do
    with {:ok, site} <- fetch_site(customer, site_id, lock: true),
         :ok <- room_for_key(site) do
      {key, credential} = SiteCredential.new(site)
      {:ok, {key, Repo.insert!(credential, log: false)}}
    end
  end

  @doc "Revokes a site's key idempotently."
  @spec revoke_key(did(), String.t(), String.t()) :: {:ok, SiteCredential.t()} | refusal()
  def revoke_key(did, site_id, key_id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, site_id),
         {:ok, credential} <- fetch_key(site, key_id) do
      case credential.revoked_at do
        nil ->
          credential
          |> Ecto.Changeset.change(revoked_at: DateTime.utc_now(:second))
          |> Repo.update()

        _revoked ->
          {:ok, credential}
      end
    end
  end

  defp allowance(name, key) do
    case RateLimiter.check(name, key) do
      :ok ->
        :ok

      {:error, :unavailable} ->
        {:error, {503, "service_unavailable", "The sign-in service is temporarily unavailable."}}

      {:error, retry_after_ms} ->
        {:error,
         {429, "rate_limited", "Please wait a moment before trying again.", retry_after_ms}}
    end
  end

  defp flatten_site_policies(%{"policies" => policies} = params) when is_map(policies) do
    allowed = ~w(requirePqHybrid requireAgentBook requireErc8004)

    with [] <- Map.keys(policies) -- allowed,
         true <- Enum.all?(Map.values(policies), &is_boolean/1) do
      mapped =
        %{}
        |> maybe_put_policy("require_pq_hybrid", policies, "requirePqHybrid")
        |> maybe_put_policy("require_agent_book", policies, "requireAgentBook")
        |> maybe_put_policy("require_erc8004", policies, "requireErc8004")

      {:ok, params |> Map.delete("policies") |> Map.merge(mapped)}
    else
      _invalid ->
        {:error,
         {400, "control_request_invalid",
          "policies may only contain boolean requirePqHybrid, requireAgentBook, or requireErc8004"}}
    end
  end

  defp flatten_site_policies(%{"policies" => _invalid}),
    do: {:error, {400, "control_request_invalid", "policies must be a JSON object of booleans"}}

  defp flatten_site_policies(params), do: {:ok, params}

  defp maybe_put_policy(acc, target, source, key) do
    case Map.fetch(source, key) do
      {:ok, val} -> Map.put(acc, target, val)
      :error -> acc
    end
  end

  defp parse_events_limit(raw),
    do: parse_bounded_int(raw, @default_events_limit, 1, @max_events_limit, "limit")

  defp parse_bounded_int(nil, default, _min, _max, _field), do: {:ok, default}

  defp parse_bounded_int(raw, _default, min, max, field) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= min and n <= max ->
        {:ok, n}

      _invalid ->
        {:error,
         {422, "control_request_invalid", "#{field} must be an integer between #{min} and #{max}"}}
    end
  end

  defp parse_bounded_int(_invalid, _default, min, max, field) do
    {:error,
     {422, "control_request_invalid", "#{field} must be an integer between #{min} and #{max}"}}
  end

  defp fetch_blocked_agent(site, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %SiteBlockedAgent{} = entry <-
           Repo.get_by(SiteBlockedAgent, id: id, site_id: site.id) do
      {:ok, entry}
    else
      _missing ->
        {:error, {404, "blocked_agent_not_found", "this site has no such blocked agent entry"}}
    end
  end

  defp room_for_blocked_agent(site) do
    count = Repo.aggregate(from(b in SiteBlockedAgent, where: b.site_id == ^site.id), :count)

    if count < @max_blocked_agents,
      do: :ok,
      else:
        {:error,
         {409, "site_block_limit",
          "this site already has #{@max_blocked_agents} blocked agent entries"}}
  end

  defp body(params, fields),
    do: only(params, fields, "the request body has fields this step does not take")

  defp query(params, fields),
    do: only(params, fields, "the query has parameters this step does not take")

  defp only(params, fields, message) do
    case Map.keys(params) -- fields do
      [] -> {:ok, params}
      _other_fields -> {:error, {400, "control_request_invalid", message}}
    end
  end

  defp fetch_customer(did) do
    case customer(did) do
      nil -> {:error, {404, "customer_not_found", "this person has no customer yet"}}
      customer -> {:ok, customer}
    end
  end

  defp active_sites(customer),
    do: from(s in Site, where: s.customer_id == ^customer.id and is_nil(s.archived_at))

  defp fetch_site(customer, id, opts \\ []) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         query = where(active_sites(customer), [s], s.id == ^id),
         query = if(opts[:lock], do: lock(query, "FOR UPDATE"), else: query),
         %Site{} = site <- Repo.one(query) do
      {:ok, site}
    else
      _missing -> {:error, {404, "site_not_found", "this person's customer has no such site"}}
    end
  end

  defp fetch_key(site, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %SiteCredential{} = credential <- Repo.get_by(SiteCredential, id: id, site_id: site.id) do
      {:ok, credential}
    else
      _missing -> {:error, {404, "site_key_not_found", "this site has no such key"}}
    end
  end

  defp room_for_key(site) do
    active =
      Repo.aggregate(
        from(k in SiteCredential, where: k.site_id == ^site.id and is_nil(k.revoked_at)),
        :count
      )

    if active < @max_keys,
      do: :ok,
      else:
        {:error,
         {409, "site_key_limit", "this site already has #{@max_keys} keys that are not revoked"}}
  end
end
