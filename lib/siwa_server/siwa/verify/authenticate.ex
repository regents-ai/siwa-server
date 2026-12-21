defmodule SiwaServer.Siwa.Verify.Authenticate do
  @moduledoc """
  Stage 1 of HTTP request verification (`SiwaServer.Siwa.HttpVerifier`): purely
  read-only envelope validation, receipt and RFC 9421 v2/v3 cryptographic
  authentication, monotonic post-quantum policy enforcement, optional onchain
  and Hello Card metadata lookups, and site denylist / trust-policy checks.

  This stage never mutates single-use replay keys, billing counters, or
  observability records, so any refusal or transient database outage leaves
  replay and billing state untouched.
  """

  alias SiwaServer.{
    AgentBook,
    AgentRegistration,
    Config,
    Ethereum,
    HelloCard,
    PostQuantum,
    RpcBulkhead,
    VerifyPlane
  }

  alias SiwaServer.Customers.Site

  @database_faults [DBConnection.ConnectionError, Postgrex.Error]
  @positive_int_regex ~r/^[1-9][0-9]*$/
  @address_regex ~r/^0x[0-9a-fA-F]{40}$/
  @policy_ranks %{ecc_only: 0, hybrid_both: 1, pq_only: 2}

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

  @doc "Validates and normalizes a `/http-verify` request envelope against the SIWA contract."
  @spec cast(map()) :: {:ok, map()} | {:error, {integer(), String.t(), String.t()}}
  def cast(params) do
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

  @doc "Authenticates a keyed site request while deferring single-use replay consumption."
  @spec authenticate_once_used(map(), Site.t()) ::
          {:ok, map(), {String.t(), DateTime.t()}} | {:error, term()}
  def authenticate_once_used(request, site) do
    authenticate_deferred(request, site.audience, Site.active_origins(site), [site.audience])
  end

  @doc """
  Runs every cryptographic, receipt, authority, and post-quantum check while
  capturing `{replay_key, expires}` without writing to `siwa_request_replays`.
  """
  @spec authenticate_deferred(map(), String.t(), [String.t()], [String.t()]) ::
          {:ok, map(), {String.t(), DateTime.t()}} | {:error, term()}
  def authenticate_deferred(request, audience, origins, wallet_audiences) do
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

  @doc """
  Reads ERC-8004 registration, World AgentBook backing, and optional Hello Card
  proof BEFORE replay consumption so transient DB outages return 503 with the
  request still unused.
  """
  @spec agent_metadata(String.t(), map(), String.t()) ::
          {:ok, map()} | {:error, {503, String.t(), String.t()}}
  def agent_metadata(wallet_address, headers, agent_subject) do
    {:ok,
     %{
       registration: AgentRegistration.latest(wallet_address),
       book: AgentBook.human(wallet_address),
       hello_card: verify_optional_hello_card(headers, agent_subject)
     }}
  rescue
    _error in @database_faults ->
      {:error,
       {503, "verification_unavailable",
        "the check could not be completed just now; send the request again, signed fresh"}}
  end

  @doc "Refuses blocked agent subjects or AgentBook human IDs before replay or billing."
  @spec check_site_denylist(Site.t(), String.t(), map() | nil) ::
          :ok | {:error, {integer(), String.t(), String.t()}}
  def check_site_denylist(site, agent_subject, book) do
    human_id = if is_map(book), do: book["humanId"], else: nil

    if VerifyPlane.blocked_agent?(site.id, agent_subject, human_id) do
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

  @doc "Enforces per-site Trust Policies (PQ hybrid, World AgentBook, ERC-8004)."
  @spec check_site_policies(Site.t(), map(), map()) ::
          :ok | {:error, {403, String.t(), String.t()}}
  def check_site_policies(site, verified, metadata) do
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

  @doc "Canonical CAIP-10 subject (`eip155:<chain_id>:<lowercase_address>`)."
  @spec subject(map()) :: String.t()
  def subject(%{"chain_id" => chain_id, "sub" => address}),
    do: "eip155:#{chain_id}:#{String.downcase(address)}"

  @doc "RFC 9421 covered components for SIWA v3 requests."
  @spec v3_covered_components(map()) :: [String.t()]
  def v3_covered_components(headers) do
    base = Enum.map(Siwa.ContractV3.components(), &elem(&1, 0))
    body_comp = Siwa.Contract.body_component()
    if Map.has_key?(headers, body_comp), do: base ++ [body_comp], else: base
  end

  @doc "Extracts a normalized CAIP-10 subject hint from unverified request headers for refusal logs."
  @spec event_subject_hint(term()) :: String.t() | nil
  def event_subject_hint(%{"headers" => headers}) when is_map(headers) do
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

  def event_subject_hint(_params), do: nil

  # Core v2/v3 cryptographic verification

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

  defp verify_optional_hello_card(headers, agent_subject) when is_map(headers) do
    case Map.get(headers, "x-siwa-hello-card") do
      token when is_binary(token) and token != "" ->
        case HelloCard.verify(String.trim(token), agent_subject) do
          {:ok, card} -> card
          {:error, _reason} -> nil
        end

      _absent ->
        nil
    end
  end

  defp verify_optional_hello_card(_headers, _agent_subject), do: nil
end
