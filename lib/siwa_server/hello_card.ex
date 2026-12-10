defmodule SiwaServer.HelloCard do
  @moduledoc """
  Hello cards: this server's signed note that a site said an agent is paired with
  a person there. An agent shows its card to other sites, which check it against
  the keys this server publishes, without asking anyone.

  An agent asks for a card itself, with a signed request addressed to this server
  (`SiwaServer.Siwa.HttpVerifier.verify_own/2`), naming the site it is paired on.
  This server then asks that site, at its first origin in `SIWA_WALLET_ORIGINS`,
  with `POST /api/agents/v1/pairing` and the body
  `{"subject": "eip155:<chain id>:<address>"}`, presenting a service token: a
  compact JWS this server signs, typed `siwa-service+jwt`, for that site's origin
  and that subject, good for 60 seconds. Only the site's answer decides:

    * `200` with exactly `name`, the agent's name there, and `person`, the
      person's profile code (the random id of their Regent profile, never a
      name), 1 to 200 characters each, and `pairedAt` (ISO 8601, UTC) gives a
      card;
    * `404` means the agent is not paired there;
    * `409` with a JSON body whose `code` is `person_has_no_profile` means the
      agent is paired there with a person who has no profile on that site
      yet, so there is no profile code to sign; any other field in the body is
      ignored;
    * anything else, no answer within 5 seconds, or a redirect, is the site
      being unavailable. It is logged with the site and the reason, never the
      token, and nothing is retried: the agent asks again.

  The card is a compact JWS typed `siwa-hello-card+jws`, signed with the first
  of `SIWA_CARD_KEYS`. Its payload has exactly eight fields: `cardId` (16 random
  bytes), `subject`, `name`, `person`, `pairedAt`, `pairedOn` (the site's
  audience), `issuedAt` and `expiresAt`, a day later. Times are ISO 8601 UTC in
  whole seconds. Nothing is stored; each card is logged by its id, site and
  subject, never with the card or the person.

  Every key is published as an Ed25519 JWK (`jwks/0`) whose `kid` is its
  RFC 7638 thumbprint, and a site checks a card against those keys.
  """

  alias SiwaServer.Config

  require Logger

  @card_typ "siwa-hello-card+jws"
  @service_typ "siwa-service+jwt"
  @card_seconds 86_400
  @token_seconds 60
  @timeout_ms 5_000

  @type card :: %{String.t() => String.t()}
  @type refusal :: {:error, {pos_integer(), String.t(), String.t()}}

  @doc "Whether this server signs hello cards: only once `SIWA_CARD_KEYS` is set."
  @spec configured() :: :ok | refusal()
  def configured do
    case Config.card_keys() do
      [] ->
        {:error,
         {503, "hello_card_not_configured", "hello cards are not turned on on this server"}}

      _keys ->
        :ok
    end
  end

  @doc """
  The published keys, as the body of `/.well-known/jwks.json`: public keys only,
  the signing key first, and an empty list while none is set.

  When `SIWA_CARD_PQ_KEYS` is set, appends FIPS 204 `ML-DSA-65` AKP JWKs
  (`kty: "AKP"`, `alg: "ML-DSA-65"`) alongside the Ed25519 keys. Unset leaves
  the JWKS identical to v2.
  """
  @spec jwks() :: %{String.t() => [map()]}
  def jwks do
    ed_keys = Enum.map(Config.card_keys(), &jwk/1)
    pq_keys = Enum.map(Config.card_pq_keys(), &pq_jwk/1)
    %{"keys" => ed_keys ++ pq_keys}
  end

  @doc """
  A card for `subject` ("eip155:<chain id>:<address>", already proven by its
  signed request), paired on the site `paired_on`, a `SIWA_WALLET_ORIGINS`
  audience, once that site says so. The answer is the eight fields and the
  signed `card`.
  """
  @spec issue(String.t(), String.t()) :: {:ok, card()} | refusal()
  def issue(subject, paired_on) do
    [seed | _published] = Config.card_keys()
    [origin | _others] = Map.fetch!(Config.wallet_origins(), paired_on)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    token =
      sign(seed, @service_typ, %{
        "iss" => SiwaServerWeb.Endpoint.url(),
        "aud" => origin,
        "sub" => subject,
        "iat" => DateTime.to_unix(now),
        "exp" => DateTime.to_unix(now) + @token_seconds,
        "jti" => encode(:crypto.strong_rand_bytes(16))
      })

    case ask_site(paired_on, origin, subject, token) do
      {:ok, pairing} ->
        fields =
          Map.merge(pairing, %{
            "cardId" => encode(:crypto.strong_rand_bytes(16)),
            "subject" => subject,
            "pairedOn" => paired_on,
            "issuedAt" => DateTime.to_iso8601(now),
            "expiresAt" => now |> DateTime.add(@card_seconds) |> DateTime.to_iso8601()
          })

        Logger.info(
          "hello card issued card_id=#{fields["cardId"]} paired_on=#{paired_on} subject=#{subject}"
        )

        issued = Map.put(fields, "card", sign(seed, @card_typ, fields))
        maybe_attach_pq_card(issued, fields)

      :not_paired ->
        {:error, {404, "hello_card_not_paired", "the site says this agent is not paired there"}}

      :no_profile ->
        {:error,
         {409, "hello_card_person_has_no_profile",
          "the site says this agent is paired with a person who has no profile there yet"}}

      {:unavailable, reason} ->
        Logger.warning("hello card pairing read failed paired_on=#{paired_on} reason=#{reason}")

        {:error,
         {502, "hello_card_site_unavailable",
          "the site could not say whether this agent is paired there"}}
    end
  end

  # The site's answer, read once: no retry, and no redirect followed.
  defp ask_site(paired_on, origin, subject, token) do
    options = [
      method: :post,
      url: origin <> "/api/agents/v1/pairing",
      json: %{"subject" => subject},
      headers: [{"authorization", "Bearer " <> token}],
      retry: false,
      redirect: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]

    :telemetry.span([:siwa_server, :hello_card, :pairing], %{audience: paired_on}, fn ->
      answer = options |> Req.request() |> pairing()
      {answer, %{audience: paired_on, result: result(answer)}}
    end)
  end

  defp pairing({:ok, %Req.Response{status: 200, body: body}}) do
    with %{"name" => name, "person" => person, "pairedAt" => paired_at} when map_size(body) == 3 <-
           body,
         true <- text?(name) and text?(person) and is_binary(paired_at),
         {:ok, paired_at, 0} <- DateTime.from_iso8601(paired_at) do
      {:ok,
       %{
         "name" => name,
         "person" => person,
         "pairedAt" => paired_at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
       }}
    else
      _other_shape -> {:unavailable, "the answer was not name, person and pairedAt"}
    end
  end

  defp pairing({:ok, %Req.Response{status: 404}}), do: :not_paired

  defp pairing({:ok, %Req.Response{status: 409, body: %{"code" => "person_has_no_profile"}}}),
    do: :no_profile

  defp pairing({:ok, %Req.Response{status: status}}), do: {:unavailable, "status #{status}"}
  defp pairing({:error, exception}), do: {:unavailable, Exception.message(exception)}

  defp result({:ok, _pairing}), do: :paired
  defp result(:not_paired), do: :not_paired
  defp result(:no_profile), do: :no_profile
  defp result({:unavailable, _reason}), do: :unavailable

  defp text?(value), do: is_binary(value) and String.length(value) in 1..200

  defp sign(seed, typ, claims) do
    header = encode(Jason.encode!(%{"alg" => "EdDSA", "typ" => typ, "kid" => jwk(seed)["kid"]}))
    payload = encode(Jason.encode!(claims))
    signature = :crypto.sign(:eddsa, :none, header <> "." <> payload, [seed, :ed25519])
    header <> "." <> payload <> "." <> encode(signature)
  end

  # The public key of `seed`, with its RFC 7638 thumbprint as `kid`: the SHA-256 of
  # the key's required members in order.
  defp jwk(seed) do
    {public_key, _seed} = :crypto.generate_key(:eddsa, :ed25519, seed)
    x = encode(public_key)
    thumbprint = :crypto.hash(:sha256, ~s({"crv":"Ed25519","kty":"OKP","x":"#{x}"}))

    %{
      "kty" => "OKP",
      "crv" => "Ed25519",
      "alg" => "EdDSA",
      "use" => "sig",
      "kid" => encode(thumbprint),
      "x" => x
    }
  end

  defp maybe_attach_pq_card(issued, fields) do
    case Config.card_pq_keys() do
      [{pub, priv} | _rest] ->
        if :mldsa65 in :crypto.supports(:public_keys) do
          {:ok, Map.put(issued, "cardPq", sign_pq(pub, priv, @card_typ, fields))}
        else
          {:error,
           {503, "pq_algorithm_unsupported",
            "post-quantum card signing is configured but ML-DSA-65 is unavailable on this runtime"}}
        end

      [] ->
        {:ok, issued}
    end
  end

  defp sign_pq(pub, priv, typ, claims) do
    header =
      encode(
        Jason.encode!(%{"alg" => "ML-DSA-65", "typ" => typ, "kid" => pq_jwk({pub, priv})["kid"]})
      )

    payload = encode(Jason.encode!(claims))
    signature = :crypto.sign(:mldsa65, :none, header <> "." <> payload, priv)
    header <> "." <> payload <> "." <> encode(signature)
  end

  # RFC 7638 / draft-ietf-cose-dilithium AKP JWK thumbprint for ML-DSA-65.
  defp pq_jwk({public_key, _private_key}) do
    pub = encode(public_key)
    thumbprint = :crypto.hash(:sha256, ~s({"alg":"ML-DSA-65","kty":"AKP","pub":"#{pub}"}))

    %{
      "kty" => "AKP",
      "alg" => "ML-DSA-65",
      "use" => "sig",
      "kid" => encode(thumbprint),
      "pub" => pub
    }
  end

  @doc """
  Verifies a compact `siwa-hello-card+jws` (`EdDSA` or `ML-DSA-65`) issued by
  this server against `SIWA_CARD_KEYS` / `SIWA_CARD_PQ_KEYS`, checking type,
  cryptographic signature, expiry, required claims, and strict binding to
  `expected_subject`.
  """
  @spec verify(String.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def verify(token, expected_subject)
      when is_binary(token) and is_binary(expected_subject) do
    with [hdr_b64, pay_b64, sig_b64] <- String.split(token, ".", parts: 4),
         {:ok, header} <- decode_json_segment(hdr_b64),
         {:ok, payload} <- decode_json_segment(pay_b64),
         {:ok, sig_bytes} <- Base.url_decode64(sig_b64, padding: false),
         :ok <- check_header(header),
         :ok <- verify_jws_signature(header, hdr_b64 <> "." <> pay_b64, sig_bytes),
         {:ok, claims} <- validate_card_claims(payload, expected_subject) do
      {:ok, Map.put(claims, "alg", header["alg"])}
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, :malformed_hello_card}
    end
  end

  def verify(_token, _expected_subject), do: {:error, :malformed_hello_card}

  defp decode_json_segment(b64) do
    with {:ok, raw} <- Base.url_decode64(b64, padding: false),
         {:ok, %{} = map} <- Jason.decode(raw) do
      {:ok, map}
    else
      _ -> {:error, :malformed_hello_card}
    end
  end

  defp check_header(%{"typ" => @card_typ, "alg" => alg}) when alg in ["EdDSA", "ML-DSA-65"],
    do: :ok

  defp check_header(_other), do: {:error, :invalid_hello_card_header}

  defp verify_jws_signature(%{"alg" => "EdDSA", "kid" => kid}, signing_input, sig_bytes) do
    keys =
      Config.card_keys()
      |> Enum.map(fn seed ->
        {pub, _} = :crypto.generate_key(:eddsa, :ed25519, seed)
        {jwk(seed)["kid"], pub}
      end)

    verify_matching_key(keys, kid, fn pub ->
      :crypto.verify(:eddsa, :none, signing_input, sig_bytes, [pub, :ed25519])
    end)
  end

  defp verify_jws_signature(%{"alg" => "ML-DSA-65", "kid" => kid}, signing_input, sig_bytes) do
    if :mldsa65 in :crypto.supports(:public_keys) do
      keys =
        Enum.map(Config.card_pq_keys(), fn {pub, priv} -> {pq_jwk({pub, priv})["kid"], pub} end)

      verify_matching_key(keys, kid, fn pub ->
        :crypto.verify(:mldsa65, :none, signing_input, sig_bytes, pub)
      end)
    else
      {:error, :pq_algorithm_unsupported}
    end
  end

  defp verify_jws_signature(_header, _signing_input, _sig_bytes),
    do: {:error, :invalid_hello_card_signature}

  defp verify_matching_key(keys, kid, verify_fn) do
    candidates =
      if is_binary(kid) and kid != "",
        do: Enum.filter(keys, &(elem(&1, 0) == kid)),
        else: keys

    if Enum.any?(candidates, fn {_k, pub} -> safe_crypto_verify(verify_fn, pub) end),
      do: :ok,
      else: {:error, :invalid_hello_card_signature}
  end

  defp safe_crypto_verify(verify_fn, pub) do
    verify_fn.(pub) == true
  rescue
    _ -> false
  end

  defp validate_card_claims(payload, expected_subject) do
    required = ~w(cardId subject name person pairedAt pairedOn issuedAt expiresAt)

    with true <- Enum.all?(required, &text?(payload[&1])),
         true <- String.downcase(payload["subject"]) == String.downcase(expected_subject),
         {:ok, expires_at, _offset} <- DateTime.from_iso8601(payload["expiresAt"]),
         :gt <- DateTime.compare(expires_at, DateTime.utc_now()) do
      {:ok, Map.take(payload, required)}
    else
      :lt -> {:error, :hello_card_expired}
      :eq -> {:error, :hello_card_expired}
      _ -> {:error, :invalid_hello_card_claims}
    end
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
