defmodule SiwaServer.Siwa.Verify.PostEffects do
  @moduledoc """
  Stage 3 of HTTP request verification (`SiwaServer.Siwa.HttpVerifier`):
  best-effort observability dispatch via `SiwaServer.TelemetryBuffer`, 60-second
  verifier-signed `ReadLease` minting, and JSON payload assembly.

  Runs strictly AFTER Stage 2 (`Verify.Commit`) succeeds (or on refusal), so
  telemetry writes never hold database locks or add latency to hot verification.
  """

  alias SiwaServer.{Config, TelemetryBuffer, VerifyPlane}
  alias SiwaServer.Customers.Site
  alias SiwaServer.Siwa.ReadLease
  alias SiwaServer.Siwa.Verify.Authenticate

  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  @doc "Enqueues verified per-site event, roster, and daily stats into `TelemetryBuffer`."
  @spec record_site_verified(Site.t(), map(), map(), String.t(), map(), integer()) :: :ok
  def record_site_verified(site, request, verified, subject, metadata, started_us) do
    effective_policy = Atom.to_string(Map.get(verified, :effective_policy, :ecc_only))
    book = metadata.book
    reg = metadata.registration
    card = metadata.hello_card

    TelemetryBuffer.record_site_event(%{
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

    TelemetryBuffer.record_site_agent_verified(site.id, %{
      subject: subject,
      effective_policy: effective_policy,
      pq_key_id: Map.get(verified, :pq_key_id),
      book: book,
      registration: reg,
      hello_card: card
    })

    TelemetryBuffer.record_site_daily_verified(site.id, subject)
  end

  @doc "Enqueues refused per-site event, roster, and daily stats into `TelemetryBuffer`."
  @spec record_site_refused(Site.t(), term(), {:error, tuple()}, integer()) :: :ok
  def record_site_refused(site, params, {:error, error_tuple}, started_us) do
    {status, code} =
      case error_tuple do
        {s, c, _msg} -> {s, c}
        {s, c, _msg, _retry} -> {s, c}
      end

    subject_hint = Authenticate.event_subject_hint(params)

    TelemetryBuffer.record_site_event(%{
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

    TelemetryBuffer.record_site_agent_refused(site.id, subject_hint)
    TelemetryBuffer.record_site_daily_refused(site.id, code)
  end

  @doc "Builds the verified `http_envelope_valid` response, minting any 60s ReadLease and recording activity."
  @spec build_answer(map(), map(), String.t(), map() | nil, map(), map(), Site.t() | nil) :: map()
  def build_answer(request, verified, audience, counted, fields, metadata, site \\ nil) do
    claims = verified.claims
    effective_policy = Map.get(verified, :effective_policy, :ecc_only)
    site_id = if match?(%Site{}, site), do: site.id, else: site
    now_ms = System.system_time(:millisecond)
    iat_s = div(now_ms, 1_000)
    lease_expires_at = lease_expires_at(request, verified, counted, site_id, now_ms)
    policy_version = safe_policy_version(lease_expires_at, site)

    pq_public_key_b64 =
      case Map.get(verified, :pq_public_key) do
        key when is_binary(key) and byte_size(key) > 0 -> Base.url_encode64(key, padding: false)
        _ -> nil
      end

    lease_tokens =
      signed_lease_tokens(lease_expires_at, %{
        iat_s: iat_s,
        request: request,
        claims: claims,
        verified: verified,
        audience: audience,
        site_id: site_id,
        metadata: metadata,
        pq_public_key_b64: pq_public_key_b64,
        policy_version: policy_version
      })

    TelemetryBuffer.record_activity(claims["sub"], audience, not is_nil(lease_expires_at))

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

  @doc "Formats keyed-site subject and period usage fields."
  @spec keyed_fields(String.t(), map() | nil) :: map()
  def keyed_fields(subject, nil), do: %{"subject" => subject}

  def keyed_fields(subject, %{new?: new?}),
    do: %{
      "subject" => subject,
      "usage" => %{"activeThisPeriod" => true, "newThisPeriod" => new?}
    }

  @doc "Builds the `site_lease_state` snapshot for local verified-read-lease SDK sync."
  @spec build_lease_state(Site.t()) :: map()
  def build_lease_state(%Site{} = site) do
    blocked = VerifyPlane.list_blocked_agents_for_site(site.id)
    policy_version = VerifyPlane.site_policy_version(site, blocked)

    blocked_subjects =
      blocked
      |> Enum.filter(&(&1.kind == :subject))
      |> Enum.map(& &1.value)

    blocked_humans =
      blocked
      |> Enum.filter(&(&1.kind == :human))
      |> Enum.map(& &1.value)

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
    }
  end

  defp safe_policy_version(nil, _site), do: nil

  defp safe_policy_version(_lease_expires_at, %Site{} = site) do
    blocked = VerifyPlane.list_blocked_agents_for_site(site.id)
    VerifyPlane.site_policy_version(site, blocked)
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
    do: Authenticate.v3_covered_components(headers)

  defp put_pq_key_id(data, nil), do: data
  defp put_pq_key_id(data, pq_key_id), do: Map.put(data, "pqKeyId", pq_key_id)

  defp put_pq_public_key(data, nil), do: data
  defp put_pq_public_key(data, pq_public_key), do: Map.put(data, "pqPublicKey", pq_public_key)

  defp put_policy_version(data, nil), do: data
  defp put_policy_version(data, version), do: Map.put(data, "policyVersion", version)

  defp lease_expires_at(
         %{lease: true, method: method},
         %{verification_method: :eoa_recovery, effective_policy: :ecc_only} = verified,
         counted,
         _site_id,
         now_ms
       )
       when is_binary(method) do
    if read_method?(method), do: compute_lease_expiry(verified, counted, now_ms), else: nil
  end

  defp lease_expires_at(%{lease: true, method: method}, verified, counted, site_id, now_ms)
       when is_binary(method) and is_binary(site_id) do
    if read_method?(method) and Config.card_keys() != [],
      do: compute_lease_expiry(verified, counted, now_ms),
      else: nil
  end

  defp lease_expires_at(_request, _verified, _counted, _site_id, _now_ms), do: nil

  defp read_method?(method), do: String.upcase(method) in ["GET", "HEAD"]

  defp compute_lease_expiry(verified, counted, now_ms) do
    lease_ends = now_ms + Config.lease_seconds() * 1_000
    expires_at = Enum.min([lease_ends, verified.claims["exp"] | period_end(counted)])

    if div(expires_at, 1_000) > div(now_ms, 1_000), do: expires_at, else: nil
  end

  defp signed_lease_tokens(nil, _ctx), do: %{}

  defp signed_lease_tokens(lease_expires_at, %{
         iat_s: iat_s,
         request: request,
         claims: claims,
         verified: verified,
         audience: audience,
         site_id: site_id,
         metadata: metadata,
         pq_public_key_b64: pq_public_key_b64,
         policy_version: policy_version
       }) do
    exp_s = div(lease_expires_at, 1_000)

    if exp_s <= iat_s do
      %{}
    else
      ReadLease.sign(
        %{
          "iss" => SiwaServerWeb.Endpoint.url(),
          "siteId" => site_id,
          "aud" => audience,
          "authority" => request.authority,
          "sub" => Authenticate.subject(claims),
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
          "iat" => iat_s,
          "exp" => exp_s
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
      )
    end
  end

  defp period_end(%{period: period}), do: [DateTime.to_unix(period.ends_at, :millisecond)]
  defp period_end(nil), do: []

  defp put_lease(data, nil), do: data

  defp put_lease(data, lease_expires_at),
    do: Map.put(data, "leaseExpiresAt", unix_ms_to_iso8601(lease_expires_at))

  defp event_field(params, key, default) when is_map(params) do
    case Map.get(params, key) do
      val when is_binary(val) and val != "" -> val
      _other -> default
    end
  end

  defp event_field(_params, _key, default), do: default

  defp elapsed_ms(started_us) do
    div(max(System.monotonic_time(:microsecond) - started_us, 0), 1_000)
  end

  defp unix_ms_to_iso8601(unix_ms),
    do: unix_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
