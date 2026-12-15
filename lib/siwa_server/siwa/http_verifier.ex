defmodule SiwaServer.Siwa.HttpVerifier do
  @moduledoc """
  Verifies signed HTTP request envelopes presented by agents signed in with
  their wallet, for the site that asks.

  A site asks in one of two ways:

    * `verify_for_key/3`: with its server key (`siwa_sk_…`), which names the
      site, its customer and its audience (`SiwaServer.Customers.site_for_key/1`).
      A key that is unknown, revoked or whose site is archived is refused before
      anything else is looked at. Then each site has its own allowance, 6,000
      requests a minute however many of its servers ask (`SiwaServer.RateLimiter`),
      and a request past it is refused with 429 before anything else is checked,
      used up or counted. After that an audience header naming another audience is
      refused, and so is a production site whose origins are not proven
      (`SiwaServer.Audiences.usable?/1`).
    * `verify/2`: with only its audience, for the Regent sites
      `SIWA_WALLET_ORIGINS` names, exactly as before server keys. This is the one
      way in without a key, until those sites move to keys. A customer's site
      is refused here: its audience needs its key.

  An agent's own request to this server, for a hello card, is checked by
  `verify_own/2` with the same library call, its authority this server's host.

  Both check the request body once, against the contract: method, absolute
  path, the host the site received it at as `authority`, string headers (names
  compared in lower case), the optional `body_digest` the site worked out from
  the body it read (the body itself never comes here) and the optional `lease`,
  and nothing else. Then they delegate to
  `Siwa.RequestAuth.verify_authenticated_request/2`, which checks:

    * the wallet receipt issued by `SiwaServer.Siwa.Wallet.verify/1`
      (signature, expiry, and audience binding),
    * the HTTP message signature over the covered components, within the
      configured timestamp tolerance,
    * that the signed `@authority` is a host of one of the site's origins, so a
      request signed for one site is refused at another,
    * that the signed content-digest is the site's body digest when the
      request had a body, and
    * single use of the signature via `SiwaServer.Siwa.ReplayStore`.

  A keyed request's single use is made after every other check, in the same
  transaction that counts its agent for the customer's billing period
  (`SiwaServer.Billing`) when the site is a production one: a request refused
  for billing or the cap is not used up, and an agent is never counted for a
  request that was not. A database fault in that step leaves neither done and
  is answered `503 verification_unavailable`, so the agent may send the request
  again, signed fresh. Only after that commits are the answer, its lease and
  the activity count made.

  Each verified request is then counted by `SiwaServer.Siwa.ActivityStore` (a
  count that cannot be written never refuses the request),
  and the answer names the agent's registry entry when it registered one
  through this server (see `SiwaServer.AgentRegistration`), and the person
  World's AgentBook last named behind the wallet (see `SiwaServer.AgentBook`).
  A keyed answer adds the agent's `subject`, and a production site's its
  `usage` this period.

  A site asks for a lease (`"lease": true`) on a request that reads. For a key's
  signature the answer adds `leaseExpiresAt`, `SiwaServer.Config.lease_seconds/0`
  from now and never past the receipt's expiry, nor past a production site's
  billing period; until then the site checks that agent's reads under the same
  receipt itself, and this server sees none of them. A smart wallet's signature
  never gets a lease.

  Library error reasons are mapped to stable client-facing status/code
  tuples by the shared contract's `refusals` (`Siwa.Contract.refusal/1`).
  """

  alias SiwaServer.{
    AgentBook,
    AgentRegistration,
    Audiences,
    Billing,
    Config,
    Customers,
    Ethereum,
    HelloCard,
    PostQuantum,
    RateLimiter,
    Repo,
    RpcBulkhead
  }

  alias SiwaServer.Customers.{Site, SiteAgent, SiteDailyStat, SiteVerificationEvent}
  alias SiwaServer.Siwa.{ActivityStore, ReadLease, ReplayStore}

  require Logger

  # What the database raises, or the replay store returns, when it cannot do the
  # step now: a lost or unavailable connection, or an error such as a lock or
  # statement timeout.
  @database_faults [DBConnection.ConnectionError, Postgrex.Error]
  @positive_int_regex ~r/^[1-9][0-9]*$/
  @address_regex ~r/^0x[0-9a-fA-F]{40}$/

  @types %{
    method: :string,
    path: :string,
    authority: :string,
    headers: :map,
    body_digest: :string,
    lease: :boolean
  }
  @fields Map.keys(@types)
  @keys Enum.map(@fields, &Atom.to_string/1)

  @type refusal ::
          {:error,
           {integer(), String.t(), String.t()} | {429, String.t(), String.t(), pos_integer()}}

  @doc "Verifies a request for a site `SIWA_WALLET_ORIGINS` names, asked for by its audience alone."
  @spec verify(map(), String.t()) :: {:ok, map()} | refusal()
  def verify(params, audience) do
    with :ok <- keyless(audience),
         {:ok, request} <- cast(params),
         {:ok, verified, replay} <-
           authenticate_deferred(
             request,
             audience,
             Map.get(Config.wallet_origins(), audience, []),
             Map.keys(Config.wallet_origins())
           ),
         {:ok, metadata} <-
           agent_metadata(verified.claims["sub"], request.headers, subject(verified.claims)),
         :ok <- consume_keyless(replay) do
      emit_verify_mode(:keyless, audience)
      {:ok, answer(request, verified, audience, nil, %{}, metadata)}
    else
      error -> refusal(error)
    end
  end

  defp consume_keyless({replay_key, expires}), do: consume_keyless(replay_key, expires)

  defp consume_keyless(replay_key, expires) do
    case ReplayStore.consume(replay_key, expires) do
      {:error, %fault{}} when fault in @database_faults ->
        {:error, {503, "verification_unavailable", "could not verify replay state"}}

      other ->
        other
    end
  rescue
    error in @database_faults ->
      _ = error
      {:error, {503, "verification_unavailable", "could not verify replay state"}}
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
  server key is presented, so local cryptographically-verified read-lease SDKs
  can invalidate stale leases immediately when policies or blocked callers change.
  """
  @spec lease_state_for_key(String.t()) :: {:ok, map()} | refusal()
  def lease_state_for_key(key) do
    with {:ok, %{site: site}} <- site(key),
         :ok <- lease_state_allowance(site) do
      blocked = Customers.list_blocked_agents_for_site(site.id)
      policy_version = Customers.site_policy_version(site, blocked)

      blocked_subjects =
        blocked
        |> Enum.filter(&(&1.kind == :subject))
        |> Enum.map(& &1.value)

      blocked_humans =
        blocked
        |> Enum.filter(&(&1.kind == :human))
        |> Enum.map(& &1.value)

      {:ok,
       %{
         "code" => "site_lease_state",
         "data" => %{
           "siteId" => site.id,
           "audience" => site.audience,
           "environment" => Atom.to_string(site.environment),
           "origins" => Site.active_origins(site),
           "policies" => %{
             "requirePqHybrid" => site.require_pq_hybrid == true,
             "requireAgentBook" => site.require_agent_book == true,
             "requireErc8004" => site.require_erc8004 == true
           },
           "policyVersion" => policy_version,
           "blockedSubjects" => blocked_subjects,
           "blockedHumans" => blocked_humans,
           "leaseSeconds" => Config.lease_seconds(),
           "jwksUrl" => "#{SiwaServerWeb.Endpoint.url()}/.well-known/jwks.json",
           "syncedAt" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
         }
       }}
    else
      error -> refusal(error)
    end
  rescue
    _error in @database_faults ->
      {:error, {503, "verification_unavailable", "could not read site lease state"}}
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

  defp verify_for_resolved_site(params, site, customer, audience, started_us) do
    with :ok <- site_allowance(site),
         :ok <- same_audience(site, audience),
         :ok <- usable(site),
         {:ok, request} <- cast(params),
         {:ok, verified, replay} <- authenticate_once_used(request, site),
         subject = subject(verified.claims),
         {:ok, metadata} <- agent_metadata(verified.claims["sub"], request.headers, subject),
         :ok <- check_site_denylist(site, subject, metadata.book),
         :ok <- check_site_policies(site, verified, metadata),
         {:ok, counted} <- use_up(site, customer, subject, replay) do
      emit_verify_mode(:keyed, site.audience)
      record_site_event_ok(site, request, verified, subject, metadata, started_us)

      {:ok,
       answer(
         request,
         verified,
         site.audience,
         counted,
         keyed_fields(subject, counted),
         metadata,
         site
       )}
    else
      error ->
        refused = refusal(error)
        record_site_event_refused(site, params, refused, started_us)
        refused
    end
  end

  defp check_site_denylist(site, subject, book) do
    human_id = if is_map(book), do: book["humanId"], else: nil

    if Customers.blocked_agent?(site.id, subject, human_id) do
      {:error, {403, "agent_blocked", "this agent is blocked by this site"}}
    else
      :ok
    end
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable",
        "the check could not be completed just now; send the request again, signed fresh"}}
  end

  defp check_site_policies(site, verified, metadata) do
    effective_policy = Map.get(verified, :effective_policy, :ecc_only)

    cond do
      site.require_pq_hybrid and effective_policy == :ecc_only ->
        {:error,
         {403, "site_policy_pq_required",
          "this site requires a SIWA v3 ML-DSA-65 post-quantum hybrid signature"}}

      site.require_agent_book and is_nil(metadata.book) ->
        {:error,
         {403, "site_policy_agent_book_required",
          "this site requires World AgentBook human backing"}}

      site.require_erc8004 and is_nil(metadata.registration) ->
        {:error,
         {403, "site_policy_erc8004_required",
          "this site requires an active ERC-8004 agent registration"}}

      true ->
        :ok
    end
  end

  defp record_site_event_ok(site, request, verified, subject, metadata, started_us) do
    effective_policy = Atom.to_string(Map.get(verified, :effective_policy, :ecc_only))
    book = metadata.book
    reg = metadata.registration
    card = metadata.hello_card

    SiteVerificationEvent.record(%{
      site_id: site.id,
      outcome: :verified,
      http_status: 200,
      error_code: nil,
      method: request.method,
      path: request.path,
      authority: request.authority,
      subject: subject,
      effective_policy: effective_policy,
      has_agent_book: not is_nil(book),
      has_erc8004: not is_nil(reg),
      agent_book_human_id: if(is_map(book), do: book["humanId"], else: nil),
      erc8004_agent_id: if(is_map(reg), do: reg["agentId"], else: nil),
      hello_card_paired_on: if(is_map(card), do: card["pairedOn"], else: nil),
      hello_card_name: if(is_map(card), do: card["name"], else: nil),
      hello_card_person: if(is_map(card), do: card["person"], else: nil),
      latency_ms: elapsed_ms(started_us)
    })

    SiteAgent.record_verified(site.id, %{
      subject: subject,
      effective_policy: effective_policy,
      pq_key_id: Map.get(verified, :pq_key_id),
      book: book,
      registration: reg,
      hello_card: card
    })

    SiteDailyStat.record_verified(site.id, subject)
  end

  defp record_site_event_refused(site, params, {:error, error_tuple}, started_us) do
    {status, code} =
      case error_tuple do
        {s, c, _msg} -> {s, c}
        {s, c, _msg, _retry} -> {s, c}
      end

    subject_hint = event_subject_hint(params)

    SiteVerificationEvent.record(%{
      site_id: site.id,
      outcome: :refused,
      http_status: status,
      error_code: code,
      method: event_field(params, "method", "UNKNOWN"),
      path: event_field(params, "path", "/"),
      authority: event_field(params, "authority", nil),
      subject: subject_hint,
      effective_policy: nil,
      has_agent_book: false,
      has_erc8004: false,
      latency_ms: elapsed_ms(started_us)
    })

    SiteAgent.record_refused(site.id, subject_hint)
    SiteDailyStat.record_refused(site.id, code)
  end

  defp event_field(params, key, default) when is_map(params) do
    case Map.get(params, key) do
      val when is_binary(val) and val != "" -> val
      _other -> default
    end
  end

  defp event_field(_params, _key, default), do: default

  defp event_subject_hint(%{"headers" => headers}) when is_map(headers) do
    lower = Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), v} end)
    wallet = lower["x-agent-wallet-address"]
    chain = lower["x-agent-chain-id"]

    with true <- is_binary(wallet) and Regex.match?(@address_regex, wallet),
         {:ok, chain_id} <- parse_positive_int(chain) do
      "eip155:#{chain_id}:#{String.downcase(wallet)}"
    else
      _ -> nil
    end
  end

  defp event_subject_hint(_params), do: nil

  defp elapsed_ms(started_us) do
    div(max(System.monotonic_time(:microsecond) - started_us, 0), 1_000)
  end

  @doc """
  Verifies a request an agent sent to this server itself, signed with its
  receipt for `audience` (`SiwaServerWeb.HelloCardController`). Only this
  server's own host, from its configured URL (`PHX_HOST`), is accepted as the
  signed authority. The request is the shape `cast/1` makes, built from the
  connection instead of a site's body. The answer is the agent's subject,
  `eip155:<chain id>:<address>`.
  """
  @spec verify_own(map(), String.t()) :: {:ok, String.t()} | refusal()
  def verify_own(request, audience) do
    with {:ok, verified, replay} <-
           authenticate_deferred(
             request,
             audience,
             [SiwaServerWeb.Endpoint.url()],
             Map.keys(Config.wallet_origins())
           ),
         :ok <- consume_keyless(replay) do
      {:ok, subject(verified.claims)}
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
           authenticate_deferred(
             request,
             audience,
             [SiwaServerWeb.Endpoint.url()],
             allowed_audiences
           ),
         subj = subject(verified.claims),
         {:ok, metadata} <- agent_metadata(verified.claims["sub"], request.headers, subj),
         :ok <- consume_keyless(replay) do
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

  defp keyless(audience) do
    cond do
      Map.has_key?(Config.wallet_origins(), audience) and Config.allow_keyless_verify?() ->
        :ok

      Map.has_key?(Config.wallet_origins(), audience) ->
        {:error, {401, "site_key_required", "this site's audience needs its server key"}}

      Customers.site_audience?(audience) ->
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
    case Customers.site_for_key(key) do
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

  # Counted per site, however many of its servers ask, before anything is checked
  # or used up and before its agent can be counted.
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

  # Method, path and authority are compared trimmed, and so are header values;
  # header names in lower case, so two spellings of one name are refused.
  defp cast(params) do
    changeset =
      {%{body_digest: nil, lease: nil}, @types}
      |> Ecto.Changeset.cast(params, @fields, empty_values: [])
      |> Ecto.Changeset.validate_required([:method, :path, :authority, :headers])

    with [] <- Map.keys(params) -- @keys,
         {:ok, request} <- Ecto.Changeset.apply_action(changeset, :verify),
         true <-
           Enum.all?(request.headers, fn {name, value} -> is_binary(name) and is_binary(value) end),
         request = %{
           request
           | method: String.trim(request.method),
             path: String.trim(request.path),
             authority: String.trim(request.authority)
         },
         false <- "" in [request.method, request.path, request.authority] do
      headers =
        Map.new(request.headers, fn {name, value} ->
          {String.downcase(name), String.trim(value)}
        end)

      cond do
        not String.starts_with?(request.path, "/") ->
          {:error, {400, "invalid_path", "path must be an absolute path"}}

        map_size(headers) != map_size(request.headers) ->
          {:error, {400, "invalid_headers", "headers must be an object of string headers"}}

        true ->
          {:ok, %{request | headers: headers}}
      end
    else
      _invalid ->
        {:error, {400, "invalid_request", "request body does not match the SIWA contract"}}
    end
  end

  @policy_ranks %{ecc_only: 0, hybrid_both: 1, pq_only: 2}

  defp authenticate(request, audience, origins, wallet_audiences, replay_store) do
    body_digest = normalize_body_digest(request[:body_digest])
    authorities = Enum.map(origins, &Siwa.Contract.authority/1)
    headers = request.headers

    with {:ok, secret} <- Config.receipt_secret(),
         :ok <- ensure_body_digest(body_digest),
         :ok <- ensure_base_headers(headers, body_digest),
         :ok <- ensure_authority(request.authority, authorities),
         {:ok, claims} <- verify_wallet_receipt(headers, secret, audience, wallet_audiences),
         {:ok, {active_creds, subject_policy}} <- load_pq_state(subject(claims)) do
      ctx = %{
        body_digest: body_digest,
        secret: secret,
        audience: audience,
        authorities: authorities,
        wallet_audiences: wallet_audiences,
        claims: claims,
        replay_store: replay_store
      }

      dispatch_auth(request, ctx, active_creds, subject_policy)
    end
  end

  defp dispatch_auth(request, ctx, active_creds, subject_policy) do
    if active_creds == [] and is_nil(subject_policy) and not pq_request?(request.headers) do
      verify_v2(
        request,
        ctx.secret,
        ctx.audience,
        ctx.authorities,
        ctx.wallet_audiences,
        ctx.replay_store
      )
    else
      verify_v3(
        request,
        ctx.body_digest,
        ctx.claims,
        active_creds,
        subject_policy,
        ctx.authorities,
        ctx.replay_store
      )
    end
  end

  defp verify_v2(request, secret, audience, authorities, wallet_audiences, replay_store) do
    base_opts = [
      receipt_secret: secret,
      audience: audience,
      authorities: authorities,
      wallet_audiences: wallet_audiences,
      signature_tolerance_seconds: Config.http_signature_tolerance_seconds(),
      replay_store: replay_store
    ]

    envelope = Map.take(request, [:method, :path, :authority, :headers, :body_digest])

    case verify_v2_attempt(envelope, base_opts, %{}) do
      {:error, :signature_lookup_failed} ->
        RpcBulkhead.with_slot(fn ->
          verify_v2_attempt(envelope, base_opts, Ethereum.chain_rpcs())
        end)

      other ->
        other
    end
  end

  defp verify_v2_attempt(envelope, base_opts, chain_rpcs) do
    case Siwa.RequestAuth.verify_authenticated_request(
           envelope,
           Keyword.put(base_opts, :chain_rpcs, chain_rpcs)
         ) do
      {:ok, verified} ->
        {:ok, Map.merge(verified, %{effective_policy: :ecc_only, pq_key_id: nil, warnings: []})}

      {:error, _reason} = error ->
        error
    end
  end

  defp verify_v3(
         request,
         body_digest,
         claims,
         active_creds,
         subject_policy,
         authorities,
         replay_store
       ) do
    headers = request.headers
    tolerance = Config.http_signature_tolerance_seconds()

    with :ok <- ensure_header_binding(headers, claims),
         :ok <- ensure_body_binding(headers, body_digest),
         :ok <- ensure_enrolled_creds(active_creds),
         {cred, high_water_policy, high_water_versions} <-
           select_pq_credential(active_creds, subject_policy, headers),
         agent_policy =
           Siwa.AlgorithmPolicy.effective_policy(
             parse_policy_atom(cred && cred.policy),
             high_water_policy
           ),
         {:ok, verified} <-
           verify_v3_with_bulkhead(
             Map.take(request, [:method, :path, :authority, :headers]),
             agent_policy: agent_policy,
             high_water_policy: high_water_policy,
             high_water_alg_versions: high_water_versions,
             pq_public_key: cred && cred.public_key,
             expected_pq_key_id: cred && cred.pq_key_id,
             expected_key_id: claims["key_id"],
             expected_wallet: claims["sub"],
             expected_chain_id: claims["chain_id"],
             audience: claims["aud"],
             body_digest: body_digest,
             authorities: authorities,
             registry: registry_for(cred),
             signature_tolerance_seconds: tolerance,
             replay_store: replay_store
           ),
         :ok <- ensure_v3_lifetime_and_key_id(headers, verified.effective_policy, tolerance) do
      {:ok,
       %{
         address: claims["sub"],
         claims: claims,
         covered_components: v3_covered_components(headers),
         verification_method: verified.ecc_method || :mldsa65,
         effective_policy: verified.effective_policy,
         pq_key_id: verified.pq_key_id,
         pq_public_key: cred && cred.public_key,
         warnings: verified.warnings
       }}
    end
  end

  defp verify_v3_with_bulkhead(envelope, base_opts) do
    case Siwa.HybridRequestAuth.verify_request(envelope, Keyword.put(base_opts, :chain_rpcs, %{})) do
      {:error, :signature_invalid} -> retry_v3_with_bulkhead(envelope, base_opts)
      other -> other
    end
  end

  defp retry_v3_with_bulkhead(envelope, base_opts) do
    if Keyword.get(base_opts, :agent_policy) == :hybrid_both and has_sig1?(envelope.headers) do
      RpcBulkhead.with_slot(fn ->
        Siwa.HybridRequestAuth.verify_request(
          envelope,
          Keyword.put(base_opts, :chain_rpcs, Ethereum.chain_rpcs())
        )
      end)
    else
      {:error, :signature_invalid}
    end
  end

  defp has_sig1?(headers) when is_map(headers) do
    sig_input = Map.get(headers, Siwa.Contract.signature_input_header(), "")
    sig = Map.get(headers, Siwa.Contract.signature_header(), "")
    String.contains?(sig_input, "sig1=") and String.contains?(sig, "sig1=")
  end

  defp ensure_enrolled_creds([]), do: {:error, :pq_signature_invalid}
  defp ensure_enrolled_creds(_creds), do: :ok

  defp load_pq_state(agent_subject) do
    {:ok,
     {PostQuantum.Credentials.active_for_subject(agent_subject),
      PostQuantum.Credentials.subject_high_water_policy(agent_subject)}}
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable",
        "the check could not be completed just now; send the request again, signed fresh"}}
  end

  defp pq_request?(headers) do
    Map.has_key?(headers, Siwa.ContractV3.pq_key_id_header()) or
      String.contains?(Map.get(headers, Siwa.Contract.signature_input_header(), ""), "sig2=") or
      String.contains?(Map.get(headers, Siwa.Contract.signature_header(), ""), "sig2=")
  end

  defp select_pq_credential(active_creds, subject_policy, headers) do
    presented_id = Map.get(headers, Siwa.ContractV3.pq_key_id_header())
    cred = Enum.find(active_creds, &(&1.pq_key_id == presented_id))

    policies =
      Enum.map(active_creds, &parse_policy_atom(&1.policy)) ++
        if(is_binary(subject_policy), do: [parse_policy_atom(subject_policy)], else: [])

    high_water_policy =
      Enum.max_by(policies, &Map.fetch!(@policy_ranks, &1), fn -> :ecc_only end)

    high_water_versions =
      Enum.reduce(active_creds, %{}, fn c, acc ->
        Map.update(acc, c.algorithm, c.alg_version, &max(&1, c.alg_version))
      end)
      |> Map.new(fn {alg, ver} -> {alg, "#{alg}@v#{ver}"} end)

    {cred, high_water_policy, high_water_versions}
  end

  defp parse_policy_atom("pq_only"), do: :pq_only
  defp parse_policy_atom("hybrid_both"), do: :hybrid_both
  defp parse_policy_atom(_other), do: :ecc_only

  defp registry_for(nil), do: Siwa.AlgorithmPolicy.default_registry()

  defp registry_for(cred) do
    registry = Siwa.AlgorithmPolicy.default_registry()

    case Map.fetch(registry, cred.algorithm) do
      {:ok, entry} ->
        updated =
          entry
          |> maybe_put(:deprecated_after, cred.deprecated_after)
          |> maybe_put(:retired_after, cred.retired_after)

        Map.put(registry, cred.algorithm, updated)

      :error ->
        registry
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp ensure_v3_lifetime_and_key_id(headers, :hybrid_both, tolerance) do
    sig_input = Map.get(headers, Siwa.Contract.signature_input_header(), "")
    key_id = Map.get(headers, Siwa.Contract.header_for("key_id"))

    with :ok <- check_label_lifetime(sig_input, "sig2", tolerance),
         :ok <- check_label_lifetime(sig_input, "sig1", tolerance) do
      check_sig1_key_id(sig_input, key_id)
    end
  end

  defp ensure_v3_lifetime_and_key_id(headers, _policy, tolerance) do
    sig_input = Map.get(headers, Siwa.Contract.signature_input_header(), "")
    check_label_lifetime(sig_input, "sig2", tolerance)
  end

  defp check_label_lifetime(sig_input, label, tolerance) do
    with {:ok, params} <- signature_label_params(sig_input, label),
         {:ok, created} <- parse_single_int_param(params, "created"),
         {:ok, expires} <- parse_single_int_param(params, "expires") do
      if expires - created <= tolerance,
        do: :ok,
        else: {:error, :request_lifetime_too_long}
    else
      _ -> {:error, :invalid_signature_input}
    end
  end

  defp check_sig1_key_id(sig_input, expected_key_id) do
    with {:ok, params} <- signature_label_params(sig_input, "sig1"),
         {:ok, presented} <- parse_single_string_param(params, "keyid"),
         true <- presented == expected_key_id do
      :ok
    else
      _ -> {:error, :signature_key_id_mismatch}
    end
  end

  # RFC 9421 allows signature parameters after `label=(...)` in any order.
  defp signature_label_params(sig_input, label) when is_binary(sig_input) do
    case Regex.run(~r/(?:^|,\s*)#{Regex.escape(label)}=\([^)]*\)(?<params>[^,]*)/, sig_input) do
      [_, params] -> {:ok, params}
      _ -> :error
    end
  end

  defp parse_single_int_param(params, name) do
    case Regex.scan(~r/;#{Regex.escape(name)}=([0-9]+)(?=;|$)/, params) do
      [[_, value]] -> {:ok, String.to_integer(value)}
      _ -> :error
    end
  end

  defp parse_single_string_param(params, name) do
    case Regex.scan(~r/;#{Regex.escape(name)}="([^"]+)"(?=;|$)/, params) do
      [[_, value]] -> {:ok, value}
      _ -> :error
    end
  end

  defp normalize_body_digest(body_digest) do
    if body_digest == Siwa.RequestAuth.content_digest_for_body(""), do: nil, else: body_digest
  end

  defp ensure_body_digest(body_digest) when is_nil(body_digest) or is_binary(body_digest), do: :ok
  defp ensure_body_digest(_body_digest), do: {:error, :invalid_request_body}

  defp ensure_base_headers(headers, body_digest) do
    missing =
      body_digest
      |> Siwa.RequestAuth.required_headers()
      |> Enum.reject(&Map.has_key?(headers, &1))

    if missing == [], do: :ok, else: {:error, :missing_signed_headers}
  end

  defp ensure_authority(authority, authorities) do
    if is_binary(authority) and authority in authorities,
      do: :ok,
      else: {:error, :authority_mismatch}
  end

  defp verify_wallet_receipt(headers, secret, audience, wallet_audiences) do
    receipt = Map.fetch!(headers, Siwa.Contract.header_for("receipt"))

    with {:ok, claims} <- verify_receipt_token(receipt, secret, audience),
         :ok <- ensure_wallet_receipt_claims(claims, wallet_audiences) do
      {:ok, claims}
    end
  end

  defp verify_receipt_token(receipt, secret, audience) do
    case Siwa.Receipt.verify(receipt, receipt_secret: secret, audience: audience) do
      {:ok, claims} -> {:ok, claims}
      {:error, :audience_required} -> {:error, :receipt_audience_required}
      {:error, :receipt_binding_mismatch} -> {:error, :receipt_binding_mismatch}
      {:error, _reason} -> {:error, :invalid_receipt}
    end
  end

  defp ensure_wallet_receipt_claims(
         %{
           "typ" => "siwa_wallet_receipt",
           "verified" => "wallet_signature",
           "sub" => sub,
           "aud" => aud,
           "chain_id" => chain_id,
           "key_id" => key_id
         } = claims,
         wallet_audiences
       )
       when is_integer(chain_id) and chain_id > 0 do
    cond do
      not valid_receipt_strings?(claims) ->
        {:error, :invalid_receipt}

      not valid_receipt_subject?(sub, key_id) ->
        {:error, :invalid_receipt}

      aud not in wallet_audiences ->
        {:error, :wallet_principal_not_allowed}

      true ->
        :ok
    end
  end

  defp ensure_wallet_receipt_claims(_claims, _wallet_audiences), do: {:error, :invalid_receipt}

  defp valid_receipt_strings?(claims) do
    Enum.all?(~w(jti sub aud nonce key_id), fn field ->
      val = Map.get(claims, field)
      is_binary(val) and byte_size(val) > 0
    end)
  end

  defp valid_receipt_subject?(sub, key_id),
    do: Regex.match?(@address_regex, sub) and same_address?(sub, key_id)

  defp ensure_header_binding(headers, claims) do
    key_id = Map.get(headers, Siwa.Contract.header_for("key_id"))
    wallet = Map.get(headers, Siwa.Contract.header_for("wallet_address"))
    chain = Map.get(headers, Siwa.Contract.header_for("chain_id"))

    cond do
      not same_address?(key_id, claims["key_id"]) ->
        {:error, :receipt_binding_mismatch}

      not same_address?(wallet, claims["sub"]) ->
        {:error, :receipt_binding_mismatch}

      parse_positive_int(chain) != {:ok, claims["chain_id"]} ->
        {:error, :chain_binding_mismatch}

      true ->
        :ok
    end
  end

  defp same_address?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same_address?(_left, _right), do: false

  defp parse_positive_int(value) when is_binary(value) do
    trimmed = String.trim(value)

    if Regex.match?(@positive_int_regex, trimmed),
      do: {:ok, String.to_integer(trimmed)},
      else: :error
  end

  defp parse_positive_int(_value), do: :error

  defp ensure_body_binding(headers, nil) do
    case Map.fetch(headers, Siwa.Contract.body_component()) do
      :error ->
        :ok

      {:ok, digest} ->
        cond do
          not content_digest?(digest) ->
            {:error, :invalid_content_digest}

          digest != Siwa.RequestAuth.content_digest_for_body("") ->
            {:error, :content_digest_mismatch}

          true ->
            :ok
        end
    end
  end

  defp ensure_body_binding(headers, body_digest) do
    cond do
      Map.get(headers, Siwa.Contract.body_component()) != body_digest ->
        {:error, :content_digest_mismatch}

      not content_digest?(body_digest) ->
        {:error, :invalid_content_digest}

      true ->
        :ok
    end
  end

  defp content_digest?(value) when is_binary(value) do
    case Regex.named_captures(
           ~r/^#{Siwa.Contract.body_algorithm()}=:(?<payload>[A-Za-z0-9+\/=]+):$/,
           value
         ) do
      %{"payload" => payload} -> match?({:ok, _decoded}, Base.decode64(payload))
      nil -> false
    end
  end

  defp content_digest?(_value), do: false

  defp v3_covered_components(headers) do
    base = Enum.map(Siwa.ContractV3.components(), &elem(&1, 0))
    body_comp = Siwa.Contract.body_component()
    if Map.has_key?(headers, body_comp), do: base ++ [body_comp], else: base
  end

  # Every check but the single use: the library's replay step, its last one
  # before success, is handed a step that only keeps the key and its end, and
  # `use_up/4` makes the use. A request the library accepts has always passed
  # that step, so an accepted request without a kept key is a fault, not a
  # refusal.
  defp authenticate_once_used(request, site) do
    authenticate_deferred(request, site.audience, Site.active_origins(site), [site.audience])
  end

  defp authenticate_deferred(request, audience, origins, wallet_audiences) do
    ref = make_ref()

    keep = fn replay_key, expires ->
      send(self(), {ref, replay_key, expires})
      :ok
    end

    result = authenticate(request, audience, origins, wallet_audiences, keep)

    kept =
      receive do
        {^ref, replay_key, expires} -> {replay_key, expires}
      after
        0 -> nil
      end

    case {result, kept} do
      {{:ok, verified}, {_key, _expires}} -> {:ok, verified, kept}
      {{:error, _reason} = error, _kept} -> error
    end
  end

  # Read before consuming the replay key so a database outage fails closed with
  # 503 while the request is still unused and can be resent.
  defp agent_metadata(wallet_address, headers, subject) do
    {:ok,
     %{
       registration: AgentRegistration.latest(wallet_address),
       book: AgentBook.human(wallet_address),
       hello_card: verify_optional_hello_card(headers, subject)
     }}
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable",
        "the check could not be completed just now; send the request again, signed fresh"}}
  end

  defp verify_optional_hello_card(headers, subject) when is_map(headers) do
    case Map.get(headers, "x-siwa-hello-card") do
      token when is_binary(token) and token != "" ->
        case HelloCard.verify(String.trim(token), subject) do
          {:ok, card} -> card
          {:error, _reason} -> nil
        end

      _absent ->
        nil
    end
  end

  defp verify_optional_hello_card(_headers, _subject), do: nil

  # A database fault in this step leaves the request unused and its agent
  # uncounted: the single use is one statement, and the use with the count one
  # transaction.
  defp use_up(site, customer, subject, kept) do
    case record(site, customer, subject, kept) do
      {:error, %fault{} = error} when fault in @database_faults -> unrecorded(site, error)
      recorded -> recorded
    end
  rescue
    error in @database_faults -> unrecorded(site, error)
  end

  # A sandbox site's request is only used up. A production site's is used up
  # and its agent counted in one transaction; a refusal from either rolls both back.
  defp record(%Site{environment: :sandbox}, _customer, _subject, {replay_key, expires}) do
    with :ok <- ReplayStore.consume(replay_key, expires), do: {:ok, nil}
  end

  defp record(%Site{environment: :production} = site, customer, subject, {replay_key, expires}) do
    Repo.transact(fn ->
      with :ok <- ReplayStore.consume(replay_key, expires),
           {:ok, period} <- Billing.period_to_count(customer),
           {:ok, new?} <- Billing.count_agent(period, site, subject) do
        {:ok, %{period: period, new?: new?}}
      end
    end)
  end

  defp unrecorded(site, error) do
    Logger.error("keyed check not recorded site=#{site.id} error=#{inspect(error.__struct__)}")

    {:error,
     {503, "verification_unavailable",
      "the check could not be recorded just now; send the request again, signed fresh"}}
  end

  defp subject(%{"chain_id" => chain_id, "sub" => address}),
    do: "eip155:#{chain_id}:#{String.downcase(address)}"

  # `counted` is the period a production site's agent was counted in, nil
  # otherwise; `fields` are added to the answer as they are.
  defp answer(request, verified, audience, counted, fields, metadata, site \\ nil) do
    claims = verified.claims
    effective_policy = Map.get(verified, :effective_policy, :ecc_only)
    site_id = if match?(%Site{}, site), do: site.id, else: site
    lease_expires_at = lease_expires_at(request, verified, counted, site_id)
    policy_version = safe_policy_version(lease_expires_at, site)

    pq_public_key_b64 =
      case Map.get(verified, :pq_public_key) do
        key when is_binary(key) and byte_size(key) > 0 -> Base.url_encode64(key, padding: false)
        _ -> nil
      end

    lease_tokens =
      signed_lease_tokens(lease_expires_at, %{
        request: request,
        claims: claims,
        verified: verified,
        audience: audience,
        site_id: site_id,
        metadata: metadata,
        pq_public_key_b64: pq_public_key_b64,
        policy_version: policy_version
      })

    record_activity(claims, audience, lease_expires_at)

    %{
      "code" => "http_envelope_valid",
      "data" =>
        %{
          "verified" => true,
          "walletAddress" => claims["sub"],
          "chainId" => claims["chain_id"],
          "keyId" => claims["key_id"],
          "verificationMethod" => Atom.to_string(verified.verification_method),
          "effectivePolicy" => Atom.to_string(effective_policy),
          "receiptExpiresAt" => unix_ms_to_iso8601(claims["exp"]),
          "requiredHeaders" => required_headers_for_policy(request.body_digest, effective_policy),
          "requiredCoveredComponents" =>
            required_components_for_policy(request.headers, request.body_digest, effective_policy),
          "coveredComponents" => verified.covered_components,
          "agentRegistration" => metadata.registration,
          "agentBook" => metadata.book,
          "helloCard" => metadata.hello_card,
          "principal" => %{
            "kind" => "wallet",
            "wallet_address" => claims["sub"],
            "chain_id" => claims["chain_id"],
            "audience" => claims["aud"]
          }
        }
        |> put_pq_key_id(Map.get(verified, :pq_key_id))
        |> put_pq_public_key(pq_public_key_b64)
        |> put_policy_version(policy_version)
        |> put_lease(lease_expires_at)
        |> Map.merge(lease_tokens)
        |> Map.merge(fields)
    }
  end

  defp safe_policy_version(nil, _site), do: nil

  defp safe_policy_version(_lease_expires_at, %Site{} = site) do
    blocked = Customers.list_blocked_agents_for_site(site.id)
    Customers.site_policy_version(site, blocked)
  rescue
    _error in @database_faults -> nil
  end

  defp safe_policy_version(_lease_expires_at, _other), do: nil

  defp required_headers_for_policy(body_digest, :ecc_only),
    do: Siwa.required_authenticated_request_headers(body_digest)

  defp required_headers_for_policy(body_digest, _pq_policy),
    do:
      Siwa.required_authenticated_request_headers(body_digest) ++
        [Siwa.ContractV3.pq_key_id_header()]

  defp required_components_for_policy(headers, body_digest, :ecc_only),
    do: Siwa.required_authenticated_request_components(headers, body_digest)

  defp required_components_for_policy(headers, _body_digest, _pq_policy),
    do: v3_covered_components(headers)

  defp put_pq_key_id(data, nil), do: data
  defp put_pq_key_id(data, pq_key_id), do: Map.put(data, "pqKeyId", pq_key_id)

  defp put_pq_public_key(data, nil), do: data
  defp put_pq_public_key(data, pq_public_key), do: Map.put(data, "pqPublicKey", pq_public_key)

  defp put_policy_version(data, nil), do: data
  defp put_policy_version(data, version), do: Map.put(data, "policyVersion", version)

  defp keyed_fields(subject, nil), do: %{"subject" => subject}

  defp keyed_fields(subject, %{new?: new?}),
    do: %{
      "subject" => subject,
      "usage" => %{"activeThisPeriod" => true, "newThisPeriod" => new?}
    }

  # A site asks for a lease only on a request that reads (`GET`/`HEAD`).
  # Classical EOA ECC-only signatures always receive `leaseExpiresAt`. Keyed
  # sites also receive verifier-signed read-lease JWS tokens (`leaseToken`, and
  # optional `leaseTokenPq`) for PQ-enrolled and smart-wallet agents when
  # `SIWA_CARD_KEYS` is configured, binding `effectivePolicy` and `pqKeyId` so a
  # site never downgrades policy locally.
  defp lease_expires_at(
         %{lease: true, method: method},
         %{verification_method: :eoa_recovery, effective_policy: :ecc_only} = verified,
         counted,
         _site_id
       )
       when is_binary(method) do
    if read_method?(method), do: compute_lease_expiry(verified, counted), else: nil
  end

  defp lease_expires_at(%{lease: true, method: method}, verified, counted, site_id)
       when is_binary(method) and is_binary(site_id) do
    if read_method?(method) and Config.card_keys() != [],
      do: compute_lease_expiry(verified, counted),
      else: nil
  end

  defp lease_expires_at(_request, _verified, _counted, _site_id), do: nil

  defp read_method?(method), do: String.upcase(method) in ["GET", "HEAD"]

  defp compute_lease_expiry(verified, counted) do
    lease_ends = System.system_time(:millisecond) + Config.lease_seconds() * 1_000
    Enum.min([lease_ends, verified.claims["exp"] | period_end(counted)])
  end

  defp signed_lease_tokens(nil, _ctx), do: %{}

  defp signed_lease_tokens(lease_expires_at, %{
         request: request,
         claims: claims,
         verified: verified,
         audience: audience,
         site_id: site_id,
         metadata: metadata,
         pq_public_key_b64: pq_public_key_b64,
         policy_version: policy_version
       }) do
    now_s = System.system_time(:second)
    exp_s = div(lease_expires_at, 1_000)

    ReadLease.sign(
      %{
        "iss" => SiwaServerWeb.Endpoint.url(),
        "siteId" => site_id,
        "aud" => audience,
        "authority" => request.authority,
        "sub" => subject(claims),
        "walletAddress" => claims["sub"],
        "keyId" => claims["key_id"],
        "chainId" => claims["chain_id"],
        "receiptJti" => claims["jti"],
        "effectivePolicy" => Atom.to_string(Map.get(verified, :effective_policy, :ecc_only)),
        "pqKeyId" => Map.get(verified, :pq_key_id),
        "pqPublicKey" => pq_public_key_b64,
        "policyVersion" => policy_version,
        "hasAgentBook" => not is_nil(metadata.book),
        "hasErc8004" => not is_nil(metadata.registration),
        "iat" => now_s,
        "exp" => exp_s
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    )
  end

  defp period_end(%{period: period}), do: [DateTime.to_unix(period.ends_at, :millisecond)]
  defp period_end(nil), do: []

  defp put_lease(data, nil), do: data

  defp put_lease(data, lease_expires_at),
    do: Map.put(data, "leaseExpiresAt", unix_ms_to_iso8601(lease_expires_at))

  # The count decides nothing, so a count that cannot be written never refuses a
  # verified request. It is counted as a failure instead.
  defp record_activity(claims, audience, lease_expires_at) do
    with {:error, _reason} <-
           ActivityStore.record(claims["sub"], audience, not is_nil(lease_expires_at)) do
      :telemetry.execute([:siwa_server, :siwa, :activity, :count_failed], %{}, %{})
    end
  rescue
    _error in @database_faults ->
      :telemetry.execute([:siwa_server, :siwa, :activity, :count_failed], %{}, %{})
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

  defp unix_ms_to_iso8601(unix_ms),
    do: unix_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
