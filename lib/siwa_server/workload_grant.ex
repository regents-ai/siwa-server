defmodule SiwaServer.WorkloadGrant do
  @moduledoc """
  Workload Authorization Grants (draft-carleton-workload-authz-grant-02): a
  short signed pass this server gives an agent for one outside authorization
  server, which checks it against the keys this server publishes and gives the
  agent an access token.

  An agent asks for one itself, with a signed request addressed to this server
  (`SiwaServer.Siwa.HttpVerifier.verify_own/2`), naming the authorization
  server's issuer as `audience`, and optionally `audTenant` and `scope`.

  Each agent is its own issuer: `<this server's URL>/issuers/eip155/<chain
  id>/<address>`, built from the subject its signed request proved. An
  authorization server that registers an issuer therefore trusts exactly one
  agent, whatever tenant value that agent puts in its grants. The issuer's
  metadata (`metadata/2`) is published at `<issuer>/.well-known/openid-configuration`
  and names the one key set at `/.well-known/workload-jwks.json` (`jwks/0`).

  The grant is a compact JWS, header exactly `alg` `ES256`, `typ`
  `oauth-wag+jwt` and `kid`, signed with the first of `SIWA_GRANT_KEYS`. Its
  claims are `iss`, `sub` (`eip155:<chain id>:<address>`), `aud` (the audience
  as sent), `iat`, `nbf` (15 seconds earlier, for receivers whose clock runs
  behind), `exp` (60 seconds after `iat`), `jti` (16
  random bytes) and, only when asked for, `scope` and `aud_tenant`. Nothing is
  stored; each grant is logged by its `jti`, the audience's host and the
  subject, never with the grant or the tenant value.

  Every key is published as a P-256 JWK whose `kid` is its RFC 7638
  thumbprint, and a receiver checks a grant against those keys.
  """

  alias SiwaServer.Config

  require Logger

  @typ "oauth-wag+jwt"
  @grant_seconds 60
  @clock_skew_seconds 15
  @jwks_path "/.well-known/workload-jwks.json"
  @chain_regex ~r/\A[1-9][0-9]*\z/
  @address_regex ~r/\A0x[0-9a-f]{40}\z/

  @type grant :: %{String.t() => String.t()}
  @type refusal :: {:error, {pos_integer(), String.t(), String.t()}}

  @doc "Whether this server signs workload grants: only once `SIWA_GRANT_KEYS` is set."
  @spec configured() :: :ok | refusal()
  def configured do
    case Config.grant_keys() do
      [] ->
        {:error,
         {503, "workload_grant_not_configured",
          "workload grants are not turned on on this server"}}

      _keys ->
        :ok
    end
  end

  @doc """
  The published keys, as the body of `/.well-known/workload-jwks.json`: public
  keys only, the signing key first, and an empty list while none is set.
  """
  @spec jwks() :: %{String.t() => [map()]}
  def jwks, do: %{"keys" => Enum.map(Config.grant_keys(), &jwk/1)}

  @doc """
  The metadata of the agent `chain`/`address` names as an issuer: exactly
  `issuer` and `jwks_uri`. `chain` is a positive decimal number and `address`
  a lowercase `0x` address; anything else is not an issuer here.
  """
  @spec metadata(String.t(), String.t()) :: {:ok, map()} | refusal()
  def metadata(chain, address) do
    if Regex.match?(@chain_regex, chain) and Regex.match?(@address_regex, address) do
      {:ok,
       %{
         "issuer" => issuer(chain, address),
         "jwks_uri" => SiwaServerWeb.Endpoint.url() <> @jwks_path
       }}
    else
      {:error,
       {404, "workload_issuer_not_found",
        "a workload issuer is /issuers/eip155/<chain id>/<lowercase 0x address>"}}
    end
  end

  @doc """
  A grant for `subject` ("eip155:<chain id>:<address>", already proven by its
  signed request), with the claims the agent asked for in `asked`: `aud`, and
  `scope` and `aud_tenant` when it named them. The answer is the signed
  `grant`, its `issuer`, `subject` and `audience`, and `expiresAt`.
  """
  @spec issue(String.t(), %{String.t() => String.t()}) :: grant()
  def issue(subject, %{"aud" => audience} = asked) do
    [key | _published] = Config.grant_keys()
    ["eip155", chain, address] = String.split(subject, ":")
    issuer = issuer(chain, address)
    now = System.os_time(:second)
    expires = now + @grant_seconds
    jti = encode(:crypto.strong_rand_bytes(16))

    claims =
      Map.merge(asked, %{
        "iss" => issuer,
        "sub" => subject,
        "iat" => now,
        "nbf" => now - @clock_skew_seconds,
        "exp" => expires,
        "jti" => jti
      })

    Logger.info(
      "workload grant issued jti=#{jti} audience_host=#{URI.parse(audience).host} subject=#{subject}"
    )

    %{
      "grant" => sign(key, claims),
      "issuer" => issuer,
      "subject" => subject,
      "audience" => audience,
      "expiresAt" => expires |> DateTime.from_unix!() |> DateTime.to_iso8601()
    }
  end

  defp issuer(chain, address),
    do: SiwaServerWeb.Endpoint.url() <> "/issuers/eip155/#{chain}/#{address}"

  # JWS ES256 (RFC 7518 section 3.4): the signature is `r || s`, 32 bytes each,
  # where `:crypto` gives the DER `ECDSA-Sig-Value`.
  defp sign(key, claims) do
    header = encode(Jason.encode!(%{"alg" => "ES256", "typ" => @typ, "kid" => jwk(key)["kid"]}))
    payload = encode(Jason.encode!(claims))
    der = :crypto.sign(:ecdsa, :sha256, header <> "." <> payload, [key, :secp256r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    header <> "." <> payload <> "." <> encode(<<r::256, s::256>>)
  end

  # The public key of `key`, with its RFC 7638 thumbprint as `kid`: the SHA-256 of
  # the key's required members in order.
  defp jwk(key) do
    {<<4, x::binary-size(32), y::binary-size(32)>>, _key} =
      :crypto.generate_key(:ecdh, :secp256r1, key)

    x = encode(x)
    y = encode(y)
    thumbprint = :crypto.hash(:sha256, ~s({"crv":"P-256","kty":"EC","x":"#{x}","y":"#{y}"}))

    %{
      "kty" => "EC",
      "crv" => "P-256",
      "alg" => "ES256",
      "use" => "sig",
      "kid" => encode(thumbprint),
      "x" => x,
      "y" => y
    }
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
