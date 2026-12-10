defmodule SiwaServerWeb.ControlController do
  @moduledoc """
  The control API a Regent site calls for its signed-in person
  (`/api/control/v1`): the person's customer, its cap and usage this billing
  period, the agents counted in it, its sites and each site's server keys, and
  its subscription and invoices through Stripe (`/api/control/v1/billing`,
  `SiwaServer.Customers`). The person is the one the control token names
  (`SiwaServerWeb.Plugs.ControlPerson`); nothing in a request chooses whose
  records it reaches.
  """

  use SiwaServerWeb, :controller

  alias SiwaServer.Billing.Price
  alias SiwaServer.{Config, Customers}
  alias SiwaServer.Customers.{Site, SiteFile}

  action_fallback SiwaServerWeb.FallbackController

  def account(conn, _params) do
    did = conn.assigns.did
    %{customer: found, period: period} = Customers.account(did)

    json(conn, %{
      "code" => "account",
      "data" => %{
        "did" => did,
        "customer" => customer(found),
        "usage" => usage(period),
        "billing" => billing(found)
      }
    })
  end

  def checkout(conn, _params) do
    with {:ok, url} <-
           Customers.checkout(conn.assigns.did, conn.body_params, conn.assigns.stripe),
         do: answer(conn, :ok, "billing_checkout", %{"url" => url})
  end

  def portal(conn, _params) do
    with {:ok, url} <- Customers.portal(conn.assigns.did, conn.body_params, conn.assigns.stripe),
         do: answer(conn, :ok, "billing_portal", %{"url" => url})
  end

  def invoices(conn, _params) do
    with {:ok, {invoices, next}} <- Customers.invoices(conn.assigns.did, conn.query_params),
         do:
           answer(conn, :ok, "invoices", %{
             "invoices" => Enum.map(invoices, &invoice/1),
             "next" => next
           })
  end

  def put_cap(conn, _params) do
    with {:ok, {updated, period}} <- Customers.set_cap(conn.assigns.did, conn.body_params),
         do:
           answer(conn, :ok, "cap_updated", %{
             "customer" => customer(updated),
             "usage" => usage(period)
           })
  end

  def agents(conn, _params) do
    with {:ok, {agents, next}} <- Customers.agents(conn.assigns.did, conn.query_params),
         do:
           answer(conn, :ok, "agents", %{"agents" => Enum.map(agents, &agent/1), "next" => next})
  end

  def create_customer(conn, _params) do
    with {:ok, created} <- Customers.create_customer(conn.assigns.did, conn.body_params),
         do: answer(conn, :created, "customer_created", customer(created))
  end

  def update_customer(conn, _params) do
    with {:ok, updated} <- Customers.update_customer(conn.assigns.did, conn.body_params),
         do: answer(conn, :ok, "customer_updated", customer(updated))
  end

  def sites(conn, _params) do
    with {:ok, sites} <- Customers.list_sites(conn.assigns.did),
         do: answer(conn, :ok, "sites", %{"sites" => Enum.map(sites, &site/1)})
  end

  def site(conn, %{"id" => id}) do
    with {:ok, found} <- Customers.get_site(conn.assigns.did, id),
         do: answer(conn, :ok, "site", site(found))
  end

  def create_site(conn, _params) do
    with {:ok, created} <- Customers.create_site(conn.assigns.did, conn.body_params),
         do: answer(conn, :created, "site_created", site(created))
  end

  def update_site(conn, %{"id" => id}) do
    with {:ok, updated} <- Customers.update_site(conn.assigns.did, id, conn.body_params),
         do: answer(conn, :ok, "site_updated", site(updated))
  end

  def archive_site(conn, %{"id" => id}) do
    with {:ok, archived} <- Customers.archive_site(conn.assigns.did, id),
         do: answer(conn, :ok, "site_archived", site(archived))
  end

  def check_site_proof(conn, %{"id" => id}) do
    with {:ok, checked} <- Customers.check_site_proof(conn.assigns.did, id),
         do: answer(conn, :ok, "site_proof_checked", site(checked))
  end

  def keys(conn, %{"id" => id}) do
    with {:ok, keys} <- Customers.list_keys(conn.assigns.did, id),
         do: answer(conn, :ok, "site_keys", %{"keys" => Enum.map(keys, &key/1)})
  end

  # The only answer that ever holds a key.
  def create_key(conn, %{"id" => id}) do
    with {:ok, {secret, created}} <- Customers.create_key(conn.assigns.did, id),
         do: answer(conn, :created, "site_key_created", Map.put(key(created), "key", secret))
  end

  def revoke_key(conn, %{"id" => id, "key_id" => key_id}) do
    with {:ok, revoked} <- Customers.revoke_key(conn.assigns.did, id, key_id),
         do: answer(conn, :ok, "site_key_revoked", key(revoked))
  end

  def blocked_agents(conn, %{"id" => id}) do
    with {:ok, blocked} <- Customers.list_blocked_agents(conn.assigns.did, id),
         do:
           answer(conn, :ok, "site_blocked_agents", %{
             "blockedAgents" => Enum.map(blocked, &blocked_agent/1)
           })
  end

  def block_agent(conn, %{"id" => id}) do
    with {:ok, blocked} <- Customers.block_agent(conn.assigns.did, id, conn.body_params),
         do: answer(conn, :created, "site_agent_blocked", blocked_agent(blocked))
  end

  def unblock_agent(conn, %{"id" => id, "block_id" => block_id}) do
    with {:ok, removed} <- Customers.unblock_agent(conn.assigns.did, id, block_id),
         do: answer(conn, :ok, "site_agent_unblocked", blocked_agent(removed))
  end

  def site_events(conn, %{"id" => id}) do
    with {:ok, events} <- Customers.list_site_events(conn.assigns.did, id, conn.query_params),
         do:
           answer(conn, :ok, "site_events", %{
             "events" => Enum.map(events, &site_event/1)
           })
  end

  defp answer(conn, status, code, data) do
    conn
    |> put_status(status)
    |> json(%{"code" => code, "data" => data})
  end

  defp customer(nil), do: nil

  defp customer(customer) do
    %{
      "id" => customer.id,
      "name" => customer.name,
      "kind" => customer.kind,
      "capCents" => customer.cap_cents,
      "createdAt" => time(customer.inserted_at),
      "updatedAt" => time(customer.updated_at)
    }
  end

  # The fee is in cents with one decimal place, sent as a string so it stays exact.
  defp usage(nil), do: nil

  defp usage(period) do
    %{
      "periodStartsAt" => time(period.starts_at),
      "periodEndsAt" => time(period.ends_at),
      "activeAgents" => period.active_agents,
      "includedAgents" => Price.included_agents(period.price_version),
      "feeCents" =>
        period.active_agents
        |> Price.fee_cents(period.price_version)
        |> Decimal.to_string(:normal),
      "capCents" => period.cap_cents,
      "maxAgents" => period.max_agents
    }
  end

  # Whether billing runs on this server, and the customer's subscription status
  # as Stripe last gave it, nil before it subscribes.
  defp billing(customer) do
    %{
      "configured" => Config.stripe() != :error,
      "subscriptionStatus" => customer && customer.subscription_status
    }
  end

  defp invoice(invoice) do
    %{
      "id" => invoice.id,
      "createdAt" => time(invoice.created_at),
      "periodStartsAt" => time(invoice.period_starts_at),
      "periodEndsAt" => time(invoice.period_ends_at),
      "totalCents" => invoice.total_cents,
      "status" => invoice.status,
      "hostedUrl" => invoice.hosted_url,
      "agents" => invoice.agents
    }
  end

  defp agent(agent) do
    %{
      "subject" => agent.subject,
      "firstVerifiedAt" => time(agent.first_verified_at),
      "firstSiteId" => agent.first_site_id
    }
  end

  defp site(site) do
    %{
      "id" => site.id,
      "name" => site.name,
      "audience" => site.audience,
      "environment" => site.environment,
      "origins" => site.origins,
      "originProof" => origin_proof(site),
      "policies" => %{
        "requirePqHybrid" => site.require_pq_hybrid,
        "requireAgentBook" => site.require_agent_book,
        "requireErc8004" => site.require_erc8004
      },
      "archivedAt" => time(site.archived_at),
      "createdAt" => time(site.inserted_at),
      "updatedAt" => time(site.updated_at)
    }
  end

  # A sandbox site needs no proof, so it shows none. A production site shows its
  # token, the address at each origin to publish it at, per-origin verification
  # state, and its last check.
  defp origin_proof(%{environment: :sandbox}), do: nil

  defp origin_proof(site) do
    %{
      "state" => site.origin_proof,
      "token" => site.origin_proof_token,
      "fileUrls" => Enum.map(site.origins, &SiteFile.url/1),
      "verifiedOrigins" => Site.active_origins(site),
      "pendingOrigins" => Site.pending_origins(site),
      "results" => site.origin_proof_results || %{},
      "checkedAt" => time(site.origin_proof_checked_at),
      "verifiedAt" => time(site.origin_proof_verified_at),
      "failureReason" => site.origin_proof_failure,
      "failedOrigin" => site.origin_proof_failed_origin
    }
  end

  defp key(credential) do
    %{
      "id" => credential.id,
      "prefix" => credential.prefix,
      "createdAt" => time(credential.inserted_at),
      "revokedAt" => time(credential.revoked_at)
    }
  end

  defp blocked_agent(entry) do
    %{
      "id" => entry.id,
      "kind" => entry.kind,
      "value" => entry.value,
      "reason" => entry.reason,
      "createdAt" => time(entry.inserted_at)
    }
  end

  defp site_event(event) do
    %{
      "id" => event.id,
      "outcome" => event.outcome,
      "httpStatus" => event.http_status,
      "errorCode" => event.error_code,
      "method" => event.method,
      "path" => event.path,
      "authority" => event.authority,
      "subject" => event.subject,
      "effectivePolicy" => event.effective_policy,
      "hasAgentBook" => event.has_agent_book,
      "hasErc8004" => event.has_erc8004,
      "latencyMs" => event.latency_ms,
      "recordedAt" => time(event.inserted_at)
    }
  end

  defp time(nil), do: nil
  defp time(at), do: DateTime.to_iso8601(at)
end
