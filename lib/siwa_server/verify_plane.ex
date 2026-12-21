defmodule SiwaServer.VerifyPlane do
  @moduledoc """
  Hot-path data-plane lookups used by request verification (`SiwaServer.Siwa.HttpVerifier`
  and `SiwaServer.Siwa.Verify.*`).

  Intentionally depends only on `SiwaServer.Repo` and read-only customer/site schemas —
  never on Stripe billing, Console CRUD, or outbound `SiteFile` origin-proof fetches —
  so verification replicas stay isolated from control-plane concerns.
  """

  import Ecto.Query

  alias SiwaServer.Customers.{Customer, Site, SiteBlockedAgent, SiteCredential}
  alias SiwaServer.Repo

  @doc """
  The site a presented server key belongs to, with its customer, while the key
  is not revoked and the site is not archived. Found by the key's SHA-256 hash.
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

  @doc "Whether any customer site, archived ones included, holds `audience`."
  @spec site_audience?(String.t()) :: boolean()
  def site_audience?(audience) when is_binary(audience),
    do: Repo.exists?(from(s in Site, where: s.audience == ^audience), log: false)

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

  @doc "Lists per-site blocked agent entries directly by site ID (for lease-state snapshots)."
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
  so local cryptographically verified read-lease SDKs invalidate stale leases immediately.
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
end
