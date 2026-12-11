defmodule SiwaServer.Customers do
  @moduledoc """
  The paid product's customer boundary: a customer, its sites and each site's
  server keys, kept for the person who owns them and changed through the
  control API (`SiwaServerWeb.ControlController`).

  Every function that reads or changes them takes the person's Privy DID, which
  only a verified control token supplies, and reaches the customer through it;
  no caller names a customer. A site or key of another customer is refused
  exactly as one that does not exist, and so is an archived site or anything
  under it.

  Request bodies are taken as sent and checked once: only the fields a step
  names, each within its rules (`SiwaServer.Customers.Customer`,
  `SiwaServer.Customers.Site`). A refusal is `{status, code, message}`, with the
  wait in milliseconds after them when it is 429, or the changeset naming the
  fields that failed.

  The customer's cap, its current billing period and the agents counted in it
  are `SiwaServer.Billing`'s, and its Stripe subscription and invoices
  `SiwaServer.Billing.Subscription`'s and `SiwaServer.Billing.Invoices`'; the
  steps here find the customer for the person.

  `site_for_key/1` is how request verification finds the site a presented
  server key belongs to (`SiwaServer.Siwa.HttpVerifier`), and `site_audience?/1`
  how it knows an audience is a customer's site, which needs its key.
  """

  import Ecto.Query

  alias SiwaServer.{Billing, Config, RateLimiter, Repo}
  alias SiwaServer.Billing.{ActiveAgent, Invoices, Period, Subscription}

  alias SiwaServer.Customers.{
    Customer,
    Site,
    SiteAgent,
    SiteBlockedAgent,
    SiteCredential,
    SiteDailyStat,
    SiteFile,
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
  @internal_owner_did "internal:regents"
  @internal_customer_name "Regents Internal"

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

  @doc """
  Sets the customer's cap (`capCents`, null for none), and its current
  period's with it (`SiwaServer.Billing.set_cap/2`).
  """
  @spec set_cap(did(), map()) :: {:ok, {Customer.t(), Period.t() | nil}} | refusal()
  def set_cap(did, params) do
    with {:ok, params} <- body(params, ~w(capCents)),
         {:ok, customer} <- fetch_customer(did),
         do: Billing.set_cap(customer, params)
  end

  @doc """
  The agents counted in the customer's current period, a page at a time
  (`SiwaServer.Billing.agents/2`), enriched with per-agent activity summaries
  across the customer's sites, and the cursor for the next page.
  """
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

  @doc """
  A Stripe Checkout page that subscribes the person's customer
  (`SiwaServer.Billing.Subscription.checkout/3`), coming back to `returnUrl`.
  """
  @spec checkout(did(), map(), map()) :: {:ok, String.t()} | refusal()
  def checkout(did, params, stripe) do
    with {:ok, params} <- body(params, ~w(returnUrl)),
         {:ok, return_url} <- Subscription.return_url(params, stripe.portal_origins),
         {:ok, customer} <- fetch_customer(did),
         do: Subscription.checkout(customer, return_url, stripe.price_id)
  end

  @doc "Stripe's billing page for the person's customer, coming back to `returnUrl`."
  @spec portal(did(), map(), map()) :: {:ok, String.t()} | refusal()
  def portal(did, params, stripe) do
    with {:ok, params} <- body(params, ~w(returnUrl)),
         {:ok, return_url} <- Subscription.return_url(params, stripe.portal_origins),
         {:ok, customer} <- fetch_customer(did),
         do: Subscription.portal(customer, return_url)
  end

  @doc """
  The customer's invoices as Stripe has them, a page at a time
  (`SiwaServer.Billing.Invoices.list/2`). At most 30 reads a minute for each
  customer, since each one asks Stripe.
  """
  @spec invoices(did(), map()) :: {:ok, {[Invoices.invoice()], String.t() | nil}} | refusal()
  def invoices(did, params) do
    with {:ok, params} <- query(params, ~w(after limit)),
         {:ok, customer} <- fetch_customer(did),
         :ok <- allowance(:siwa_billing_invoices, customer.id),
         do: Invoices.list(customer, params)
  end

  @doc "Makes the person's customer, `paid`, unless they have one already."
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

  @doc "The customer's sites that are not archived, oldest first."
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

  @doc "One of the customer's sites that is not archived."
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

  @doc """
  Checks a production site's pending origins now: reads each unverified origin's
  site file (`SiwaServer.Customers.SiteFile`) concurrently and compares it,
  surrounding whitespace ignored, with the site's token.

  Already-verified origins remain live throughout: any origin that proves
  ownership is added to `verified_origins` immediately so zero-downtime origin
  additions never interrupt verified origins. Once every origin in `origins` is
  proven, `origin_proof` becomes `:verified`. At most 10 checks a minute per site.
  """
  @spec check_site_proof(did(), String.t()) :: {:ok, Site.t()} | refusal()
  def check_site_proof(did, id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, id),
         do: check_proof(customer, site)
  end

  defp check_proof(_customer, %Site{environment: :sandbox}),
    do: {:error, {409, "site_proof_not_needed", "a sandbox site needs no proof of its origins"}}

  defp check_proof(_customer, %Site{origin_proof: :verified} = site) do
    if Site.pending_origins(site) == [],
      do: {:ok, site},
      else: check_pending_origins(site)
  end

  defp check_proof(customer, %Site{origin_proof: :unverified} = site) do
    with :ok <- allowance(:siwa_site_proof, site.id),
         do: record_proof(customer, site, probe_pending_origins(site))
  end

  defp check_pending_origins(%Site{} = site) do
    with :ok <- allowance(:siwa_site_proof, site.id) do
      customer = Repo.get!(Customer, site.customer_id)
      record_proof(customer, site, probe_pending_origins(site))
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

  # Probes every pending (unverified) origin in parallel; already-verified origins
  # stay proven so adding a new origin never breaks live traffic on existing ones.
  defp probe_pending_origins(site) do
    pending = Site.pending_origins(site)

    pending
    |> Task.async_stream(&proof_at(&1, site.origin_proof_token),
      max_concurrency: max(length(pending), 1),
      timeout: :infinity
    )
    |> Enum.zip(pending)
    |> Enum.map(fn {{:ok, result}, origin} -> {origin, result} end)
  end

  defp proof_at(origin, token) do
    case SiteFile.fetch(origin) do
      {:ok, body} -> if String.trim(body) == token, do: :proven, else: :wrong_token
      {:error, reason} -> reason
    end
  end

  defp record_proof(customer, site, outcomes) do
    now = DateTime.utc_now(:second)
    outcome_fields = build_proof_outcome(site, outcomes, now)

    checked =
      from s in Site,
        where: s.id == ^site.id and s.origins == ^site.origins and is_nil(s.archived_at),
        select: s

    case Repo.update_all(
           checked,
           set: [origin_proof_checked_at: now, updated_at: now] ++ outcome_fields
         ) do
      {1, [recorded]} -> {:ok, recorded}
      {0, []} -> fetch_site(customer, site.id)
    end
  end

  defp build_proof_outcome(site, outcomes, now) do
    now_iso = DateTime.to_iso8601(now)
    previously_verified = Site.active_origins(site)
    newly_verified = for {origin, :proven} <- outcomes, do: origin

    merged_verified =
      Enum.filter(site.origins, &(&1 in previously_verified or &1 in newly_verified))

    updated_results = merge_proof_results(site, outcomes, now_iso)

    if merged_verified == site.origins do
      [
        origin_proof: :verified,
        verified_origins: merged_verified,
        origin_proof_results: updated_results,
        origin_proof_verified_at: now,
        origin_proof_failure: nil,
        origin_proof_failed_origin: nil
      ]
    else
      {failed_origin, reason} = first_proof_failure(outcomes)

      [
        origin_proof: :unverified,
        verified_origins: merged_verified,
        origin_proof_results: updated_results,
        origin_proof_verified_at:
          if(newly_verified != [], do: now, else: site.origin_proof_verified_at),
        origin_proof_failure: reason,
        origin_proof_failed_origin: failed_origin
      ]
    end
  end

  defp merge_proof_results(site, outcomes, now_iso) do
    prev_results = Map.take(site.origin_proof_results || %{}, site.origins)

    Enum.reduce(outcomes, prev_results, fn
      {origin, :proven}, acc ->
        Map.put(acc, origin, %{
          "state" => "verified",
          "checkedAt" => now_iso,
          "verifiedAt" => now_iso
        })

      {origin, reason}, acc ->
        Map.put(acc, origin, %{
          "state" => "failed",
          "checkedAt" => now_iso,
          "failureReason" => Atom.to_string(reason)
        })
    end)
  end

  defp first_proof_failure(outcomes) do
    Enum.find_value(outcomes, {nil, nil}, fn
      {_origin, :proven} -> nil
      {origin, reason} -> {origin, reason}
    end)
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

  @doc "Lists per-site blocked agent entries directly by site ID (used for lease-state snapshots)."
  @spec list_blocked_agents_for_site(String.t()) :: [SiteBlockedAgent.t()]
  def list_blocked_agents_for_site(site_id) when is_binary(site_id) do
    Repo.all(
      from(b in SiteBlockedAgent,
        where: b.site_id == ^site_id,
        order_by: [asc: b.kind, asc: b.value]
      ),
      log: false
    )
  end

  @doc """
  Deterministic policy & denylist version hash for a site (`sha256` hex).
  Changes whenever the site's trust policies, active origins, or denylist change
  so local verified-read-lease SDKs can invalidate stale cached leases immediately.
  """
  @spec site_policy_version(Site.t(), [SiteBlockedAgent.t()]) :: String.t()
  def site_policy_version(%Site{} = site, blocked_entries) when is_list(blocked_entries) do
    canonical =
      Jason.encode!(%{
        "requirePqHybrid" => site.require_pq_hybrid == true,
        "requireAgentBook" => site.require_agent_book == true,
        "requireErc8004" => site.require_erc8004 == true,
        "origins" => site |> Site.active_origins() |> Enum.sort(),
        "blocked" =>
          blocked_entries
          |> Enum.map(fn entry -> "#{entry.kind}:#{entry.value}" end)
          |> Enum.sort()
      })

    :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
  end

  @doc "True when `subject` or `human_id` is on `site_id`'s denylist."
  @spec blocked_agent?(String.t(), String.t(), String.t() | nil) :: boolean()
  def blocked_agent?(site_id, subject, nil) do
    Repo.exists?(
      from(b in SiteBlockedAgent,
        where: b.site_id == ^site_id and b.kind == :subject and b.value == ^subject
      ),
      log: false
    )
  end

  def blocked_agent?(site_id, subject, human_id) when is_binary(human_id) do
    normalized_human =
      if String.starts_with?(human_id, "0x"), do: String.downcase(human_id), else: human_id

    Repo.exists?(
      from(b in SiteBlockedAgent,
        where:
          b.site_id == ^site_id and
            ((b.kind == :subject and b.value == ^subject) or
               (b.kind == :human and b.value == ^normalized_human))
      ),
      log: false
    )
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

  @doc """
  Archives a site: it is kept with its audience, which no other site may take,
  and no longer listed or found, so its keys stop working.
  """
  @spec archive_site(did(), String.t()) :: {:ok, Site.t()} | refusal()
  def archive_site(did, id) do
    with {:ok, customer} <- fetch_customer(did),
         {:ok, site} <- fetch_site(customer, id) do
      site |> Ecto.Changeset.change(archived_at: DateTime.utc_now(:second)) |> Repo.update()
    end
  end

  @doc "A site's keys, revoked ones included, newest first."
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

  @doc """
  Makes a server key for a site: the key, which is never shown again, and its
  record. A site has at most #{@max_keys} keys that are not revoked. Its row is
  locked while they are counted, so two requests at once cannot both take the
  last place.
  """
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

  @doc "Revokes a site's key; it is kept. Revoking it again changes nothing."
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

  @doc """
  The site a presented server key belongs to, with its customer, while the key
  is not revoked and the site not archived. Found by the key's hash.
  """
  @spec site_for_key(String.t()) :: {:ok, %{site: Site.t(), customer: Customer.t()}} | :error
  def site_for_key(key) when is_binary(key) do
    query =
      from k in SiteCredential,
        join: s in assoc(k, :site),
        join: c in assoc(s, :customer),
        where:
          k.key_hash == ^SiteCredential.hash(key) and is_nil(k.revoked_at) and
            is_nil(s.archived_at),
        select: %{site: s, customer: c}

    case Repo.one(query, log: false) do
      nil -> :error
      found -> {:ok, found}
    end
  end

  @doc "Whether a customer's site, archived ones included, holds `audience`."
  @spec site_audience?(String.t()) :: boolean()
  def site_audience?(audience), do: Repo.exists?(from s in Site, where: s.audience == ^audience)

  @doc """
  Operator helper (never exposed on the public Control API): ensures one
  unbilled `:internal` customer (`owner_did: "internal:regents"`) exists and
  provisions or syncs a verified `:production` site for every audience listed
  in `SIWA_WALLET_ORIGINS`.
  """
  @spec provision_internal_sites!() :: [map()]
  def provision_internal_sites! do
    customer = ensure_internal_customer!()
    now = DateTime.utc_now(:second)

    Config.wallet_origins()
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {audience, origins} ->
      site = upsert_internal_site!(customer, audience, origins, now)
      active_keys = active_key_count(site.id)

      %{
        audience: site.audience,
        site_id: site.id,
        origins: site.origins,
        active_keys: active_keys
      }
    end)
  end

  @doc """
  Operator helper (never exposed on the public Control API): issues a fresh
  `siwa_sk_live_...` server key for one internal Regent audience listed in
  `SIWA_WALLET_ORIGINS`, provisioning the internal customer and site first if
  absent. Returns the raw key string so callers can pipe it directly into a
  secret manager without printing it.
  """
  @spec issue_internal_site_key!(String.t()) :: String.t()
  def issue_internal_site_key!(audience) when is_binary(audience) do
    unless Map.has_key?(Config.wallet_origins(), audience) do
      raise ArgumentError, "audience #{inspect(audience)} is not listed in SIWA_WALLET_ORIGINS"
    end

    customer = ensure_internal_customer!()
    origins = Map.fetch!(Config.wallet_origins(), audience)
    site = upsert_internal_site!(customer, audience, origins, DateTime.utc_now(:second))

    {:ok, {key, _credential}} =
      Repo.transact(fn ->
        with {:ok, locked_site} <- fetch_site(customer, site.id, lock: true),
             :ok <- room_for_key(locked_site) do
          {raw_key, credential} = SiteCredential.new(locked_site)
          {:ok, {raw_key, Repo.insert!(credential, log: false)}}
        end
      end)

    key
  end

  @doc """
  Operator helper for Stripe test-to-live transition: converts `customer_id`
  to `kind: :internal` and clears any test-mode Stripe customer/subscription
  fields so billing workers no longer report or reconcile it against Stripe.
  """
  @spec convert_customer_to_internal!(String.t()) :: Customer.t()
  def convert_customer_to_internal!(customer_id) when is_binary(customer_id) do
    customer = Repo.get!(Customer, customer_id)

    customer
    |> Ecto.Changeset.change(
      kind: :internal,
      stripe_customer_id: nil,
      stripe_subscription_id: nil,
      subscription_status: nil,
      stripe_synced_at: nil
    )
    |> Repo.update!()
  end

  defp ensure_internal_customer! do
    case Repo.get_by(Customer, owner_did: @internal_owner_did) do
      %Customer{} = existing ->
        existing

      nil ->
        %Customer{owner_did: @internal_owner_did, name: @internal_customer_name, kind: :internal}
        |> Repo.insert!()
    end
  end

  defp upsert_internal_site!(customer, audience, origins, now) do
    now_iso = DateTime.to_iso8601(now)

    results =
      Map.new(origins, fn origin ->
        {origin, %{"state" => "verified", "checkedAt" => now_iso, "verifiedAt" => now_iso}}
      end)

    case Repo.get_by(Site, audience: audience) do
      %Site{customer_id: customer_id} = existing when customer_id == customer.id ->
        existing
        |> Ecto.Changeset.change(
          origins: origins,
          verified_origins: origins,
          origin_proof_results: results,
          origin_proof: :verified,
          origin_proof_checked_at: now,
          origin_proof_verified_at: existing.origin_proof_verified_at || now,
          origin_proof_failure: nil,
          origin_proof_failed_origin: nil,
          archived_at: nil
        )
        |> Repo.update!()

      %Site{} = other ->
        raise "audience #{audience} is already owned by customer #{other.customer_id}"

      nil ->
        %Site{
          customer_id: customer.id,
          name: "Regents #{audience}",
          audience: audience,
          environment: :production,
          origins: origins,
          verified_origins: origins,
          origin_proof_results: results,
          origin_proof: :verified,
          origin_proof_checked_at: now,
          origin_proof_verified_at: now
        }
        |> Repo.insert!()
    end
  end

  defp active_key_count(site_id) do
    Repo.aggregate(
      from(k in SiteCredential, where: k.site_id == ^site_id and is_nil(k.revoked_at)),
      :count
    )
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
