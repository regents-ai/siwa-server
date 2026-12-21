defmodule SiwaServer.ControlPlane.InternalProvisioning do
  @moduledoc """
  Operator-only provisioning helpers for internal unbilled Regent apps.
  Never exposed on the public Control API.
  """

  import Ecto.Query

  alias SiwaServer.{Config, Repo}
  alias SiwaServer.Customers.{Customer, Site, SiteCredential}

  @max_keys 5
  @internal_owner_did "internal:regents"
  @internal_customer_name "Regents Internal"

  @doc """
  Ensures one unbilled `:internal` customer (`owner_did: "internal:regents"`)
  exists and provisions or syncs a verified `:production` site for every
  audience listed in `SIWA_WALLET_ORIGINS`.
  """
  @spec provision_internal_sites!() :: [map()]
  def provision_internal_sites! do
    customer = ensure_internal_customer!()
    now = DateTime.utc_now(:second)

    Config.wallet_origins()
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {audience, origins} ->
      site = upsert_internal_site!(customer, audience, origins, now)

      %{
        audience: site.audience,
        site_id: site.id,
        origins: site.origins,
        active_keys: active_key_count(site.id)
      }
    end)
  end

  @doc """
  Issues a fresh `siwa_sk_live_...` server key for one internal Regent audience
  listed in `SIWA_WALLET_ORIGINS`, provisioning the internal customer and site
  first if absent. Returns the raw key string so operators can pipe it directly
  into a secret manager without printing it.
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
        locked_site =
          Repo.one!(
            from(s in Site,
              where: s.id == ^site.id and s.customer_id == ^customer.id and is_nil(s.archived_at),
              lock: "FOR UPDATE"
            )
          )

        if active_key_count(locked_site.id) < @max_keys do
          {raw_key, credential} = SiteCredential.new(locked_site)
          {:ok, {raw_key, Repo.insert!(credential, log: false)}}
        else
          {:error,
           {409, "site_key_limit", "this site already has #{@max_keys} keys that are not revoked"}}
        end
      end)

    key
  end

  @doc """
  Converts `customer_id` to `kind: :internal` and clears any test-mode Stripe
  customer/subscription fields so billing workers no longer report or reconcile
  it against Stripe.
  """
  @spec convert_customer_to_internal!(String.t()) :: Customer.t()
  def convert_customer_to_internal!(customer_id) when is_binary(customer_id) do
    Repo.get!(Customer, customer_id)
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
end
