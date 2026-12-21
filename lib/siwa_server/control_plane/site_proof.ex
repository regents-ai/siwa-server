defmodule SiwaServer.ControlPlane.SiteProof do
  @moduledoc """
  Control-plane domain ownership proofs for production sites.

  Reads each pending origin's `/.well-known/siwa-site.txt` file concurrently via
  `SiwaServer.Customers.SiteFile` while preserving already-verified origins so
  zero-downtime origin additions never interrupt live traffic.
  """

  import Ecto.Query

  alias SiwaServer.Customers.{Customer, Site, SiteFile}
  alias SiwaServer.{RateLimiter, Repo}

  @type refusal ::
          {:error,
           {pos_integer(), String.t(), String.t()}
           | {429, String.t(), String.t(), pos_integer()}}

  @doc "Probes pending origins for `site` and persists updated origin-proof results."
  @spec check(Customer.t(), Site.t(), (Customer.t(), String.t() -> {:ok, Site.t()} | refusal())) ::
          {:ok, Site.t()} | refusal()
  def check(_customer, %Site{environment: :sandbox}, _refetch_site),
    do: {:error, {409, "site_proof_not_needed", "a sandbox site needs no proof of its origins"}}

  def check(customer, %Site{origin_proof: :verified} = site, refetch_site) do
    if Site.pending_origins(site) == [],
      do: {:ok, site},
      else: run_proof(customer, site, refetch_site)
  end

  def check(customer, %Site{origin_proof: :unverified} = site, refetch_site) do
    run_proof(customer, site, refetch_site)
  end

  defp run_proof(customer, site, refetch_site) do
    with :ok <- allowance(site.id) do
      record_proof(customer, site, probe_pending_origins(site), refetch_site)
    end
  end

  defp allowance(site_id) do
    case RateLimiter.check(:siwa_site_proof, site_id) do
      :ok ->
        :ok

      {:error, :unavailable} ->
        {:error, {503, "service_unavailable", "The sign-in service is temporarily unavailable."}}

      {:error, retry_after_ms} ->
        {:error,
         {429, "rate_limited", "Please wait a moment before trying again.", retry_after_ms}}
    end
  end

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

  defp record_proof(customer, site, outcomes, refetch_site) do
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
      {0, []} -> refetch_site.(customer, site.id)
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
end
