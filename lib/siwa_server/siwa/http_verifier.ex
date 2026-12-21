defmodule SiwaServer.Siwa.HttpVerifier do
  @moduledoc """
  Orchestrates HTTP request verification across three separated stages:

    1. `SiwaServer.Siwa.Verify.Authenticate` — read-only envelope validation,
       v2/v3 hybrid crypto, monotonic PQ policies, optional metadata/onchain
       evidence, and per-site denylist / trust-policy checks.
    2. `SiwaServer.Siwa.Verify.Commit` — minimal atomic PostgreSQL transaction
       consuming the single-use replay key and counting monthly active agents
       (populating `SiwaServer.Billing.AgentCache` strictly after commit).
    3. `SiwaServer.Siwa.Verify.PostEffects` — batched best-effort observability
       via `SiwaServer.TelemetryBuffer`, 60-second signed `ReadLease` minting,
       and response formatting.

  All site-key and denylist lookups cross `SiwaServer.VerifyPlane` rather than
  the customer control plane.
  """

  alias SiwaServer.{Audiences, Config, RateLimiter, VerifyPlane}
  alias SiwaServer.Customers.Site
  alias SiwaServer.Siwa.Verify.{Authenticate, Commit, PostEffects}

  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  @type refusal ::
          {:error,
           {integer(), String.t(), String.t()} | {429, String.t(), String.t(), pos_integer()}}

  @doc "Verifies a request for a site `SIWA_WALLET_ORIGINS` names, asked for by its audience alone."
  @spec verify(map(), String.t()) :: {:ok, map()} | refusal()
  def verify(params, audience) do
    with :ok <- keyless(audience),
         {:ok, request} <- Authenticate.cast(params),
         {:ok, verified, replay} <-
           Authenticate.authenticate_deferred(
             request,
             audience,
             Map.get(Config.wallet_origins(), audience, []),
             Map.keys(Config.wallet_origins())
           ),
         {:ok, metadata} <-
           Authenticate.agent_metadata(
             verified.claims["sub"],
             request.headers,
             Authenticate.subject(verified.claims)
           ),
         :ok <- Commit.consume_keyless(replay) do
      emit_verify_mode(:keyless, audience)
      {:ok, PostEffects.build_answer(request, verified, audience, nil, %{}, metadata)}
    else
      error -> refusal(error)
    end
  end

  @doc """
  Verifies a request for the site whose server key the site presents.
  `audience` is the site's `x-siwa-audience` header, or nil when it sent none.
  """
  @spec verify_for_key(map(), String.t(), String.t() | nil) :: {:ok, map()} | refusal()
  def verify_for_key(params, key, audience) do
    started_us = System.monotonic_time(:microsecond)

    case site(key) do
      {:ok, %{site: site, customer: customer}} ->
        verify_for_resolved_site(params, site, customer, audience, started_us)

      error ->
        refusal(error)
    end
  end

  @doc """
  Returns the current trust-policy and denylist snapshot for the site whose
  server key is presented, so local cryptographically verified read-lease SDKs
  can invalidate stale leases immediately when policies or blocked callers change.
  """
  @spec lease_state_for_key(String.t()) :: {:ok, map()} | refusal()
  def lease_state_for_key(key) do
    with {:ok, %{site: site}} <- site(key),
         :ok <- lease_state_allowance(site) do
      {:ok, PostEffects.build_lease_state(site)}
    else
      error -> refusal(error)
    end
  rescue
    _error in @database_faults ->
      {:error, {503, "verification_unavailable", "could not read site lease state"}}
  end

  @doc """
  Verifies a request an agent sent to this server itself, signed with its
  receipt for `audience` (`SiwaServerWeb.HelloCardController`).
  """
  @spec verify_own(map(), String.t()) :: {:ok, String.t()} | refusal()
  def verify_own(request, audience) do
    with {:ok, verified, replay} <-
           Authenticate.authenticate_deferred(
             request,
             audience,
             [SiwaServerWeb.Endpoint.url()],
             Map.keys(Config.wallet_origins())
           ),
         :ok <- Commit.consume_keyless(replay) do
      {:ok, Authenticate.subject(verified.claims)}
    else
      error -> refusal(error)
    end
  end

  @doc """
  Verifies a signed agent request addressed directly to this server (for example
  `POST /api/shared/siwa/wall/sign-in`), returning full verified identity, PQ
  mode, Hello Card pairing, ERC-8004 registration, and AgentBook signals.
  """
  @spec verify_own_detailed(map(), String.t()) :: {:ok, map()} | refusal()
  def verify_own_detailed(request, audience) do
    allowed_audiences =
      [Audiences.wall_audience() | Map.keys(Config.wallet_origins())] |> Enum.uniq()

    with {:ok, verified, replay} <-
           Authenticate.authenticate_deferred(
             request,
             audience,
             [SiwaServerWeb.Endpoint.url()],
             allowed_audiences
           ),
         subj = Authenticate.subject(verified.claims),
         {:ok, metadata} <-
           Authenticate.agent_metadata(verified.claims["sub"], request.headers, subj),
         :ok <- Commit.consume_keyless(replay) do
      {:ok,
       %{
         subject: subj,
         wallet_address: verified.claims["sub"],
         chain_id: verified.claims["chain_id"],
         audience: verified.claims["aud"],
         effective_policy: Map.get(verified, :effective_policy, :ecc_only),
         pq_key_id: Map.get(verified, :pq_key_id),
         registration: metadata.registration,
         book: metadata.book,
         hello_card: metadata.hello_card
       }}
    else
      error -> refusal(error)
    end
  end

  defp verify_for_resolved_site(params, site, customer, audience, started_us) do
    with {:ok, {request, verified, subject, metadata, replay}} <-
           authenticate_keyed(params, site, audience),
         {:ok, counted} <- Commit.commit_keyed(site, customer, subject, replay) do
      emit_verify_mode(:keyed, site.audience)
      PostEffects.record_site_verified(site, request, verified, subject, metadata, started_us)

      {:ok,
       PostEffects.build_answer(
         request,
         verified,
         site.audience,
         counted,
         PostEffects.keyed_fields(subject, counted),
         metadata,
         site
       )}
    else
      error ->
        refused = refusal(error)
        PostEffects.record_site_refused(site, params, refused, started_us)
        refused
    end
  end

  defp authenticate_keyed(params, site, audience) do
    with :ok <- site_allowance(site),
         :ok <- same_audience(site, audience),
         :ok <- usable(site),
         {:ok, request} <- Authenticate.cast(params),
         {:ok, verified, replay} <- Authenticate.authenticate_once_used(request, site),
         subject = Authenticate.subject(verified.claims),
         {:ok, metadata} <-
           Authenticate.agent_metadata(verified.claims["sub"], request.headers, subject),
         :ok <- Authenticate.check_site_denylist(site, subject, metadata.book),
         :ok <- Authenticate.check_site_policies(site, verified, metadata) do
      {:ok, {request, verified, subject, metadata, replay}}
    end
  end

  defp keyless(audience) do
    cond do
      Map.has_key?(Config.wallet_origins(), audience) and Config.allow_keyless_verify?() ->
        :ok

      Map.has_key?(Config.wallet_origins(), audience) ->
        {:error, {401, "site_key_required", "this site's audience needs its server key"}}

      VerifyPlane.site_audience?(audience) ->
        {:error, {401, "site_key_required", "this site's audience needs its server key"}}

      true ->
        {:error,
         {403, "wallet_audience_disabled",
          "wallet author sign-in is not enabled for this audience"}}
    end
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable", "the sign-in service is temporarily unavailable"}}
  end

  defp emit_verify_mode(mode, audience) do
    :telemetry.execute([:siwa_server, :siwa, :http_verify, :mode], %{count: 1}, %{
      mode: mode,
      audience: audience
    })
  end

  defp site(key) do
    case VerifyPlane.site_for_key(key) do
      {:ok, found} ->
        {:ok, found}

      :error ->
        {:error,
         {401, "site_key_invalid", "the server key is not valid, revoked, or its site archived"}}
    end
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable", "the sign-in service is temporarily unavailable"}}
  end

  defp site_allowance(site) do
    case RateLimiter.check(:siwa_keyed_site, site.id) do
      :ok ->
        :ok

      {:error, :unavailable} ->
        {:error, {503, "verification_unavailable", "could not check site rate limit"}}

      {:error, retry_after_ms} ->
        {:error,
         {429, "site_rate_limited", "this site has sent too many requests to check this minute",
          retry_after_ms}}
    end
  end

  defp lease_state_allowance(site) do
    case RateLimiter.check(:siwa_lease_state, site.id) do
      :ok ->
        :ok

      {:error, :unavailable} ->
        {:error, {503, "verification_unavailable", "could not check site allowance"}}

      {:error, retry_after_ms} ->
        {:error, {429, "rate_limited", "site lease-state sync limit exceeded", retry_after_ms}}
    end
  end

  defp same_audience(_site, nil), do: :ok
  defp same_audience(%Site{audience: audience}, audience), do: :ok

  defp same_audience(_site, _audience),
    do:
      {:error,
       {401, "site_audience_mismatch", "x-siwa-audience is not the audience of the key's site"}}

  defp usable(site) do
    if Audiences.usable?(site),
      do: :ok,
      else: {:error, {403, "site_not_verified", "this production site's origins are not proven"}}
  end

  defp refusal({:error, {_status, _code, _message}} = error), do: error
  defp refusal({:error, {429, _code, _message, _retry_after_ms}} = error), do: error

  defp refusal({:error, :rpc_bulkhead_saturated}) do
    {:error,
     {503, "rpc_verification_saturated",
      "wallet signature verification capacity temporarily saturated; retry shortly"}}
  end

  defp refusal({:error, reason}), do: {:error, map_shared_error(reason)}

  defp map_shared_error(reason) do
    case Siwa.ContractV3.refusal(reason) do
      nil -> {500, "request_replay_failed", "could not verify replay state"}
      refusal -> refusal
    end
  end
end
