defmodule SiwaServer.Siwa.ReadLease do
  @moduledoc """
  Verifier-signed short-lived read-only leases (`siwa-read-lease+jws`) for
  `POST /api/shared/siwa/http-verify` when a site requests `"lease": true` on a
  read (`GET` or `HEAD`).

  Classical ECC-only EOA signatures already receive `leaseExpiresAt`. Issuing a
  compact JWS signed with this server's published `/.well-known/jwks.json` keys
  (`SIWA_CARD_KEYS`, plus optional `SIWA_CARD_PQ_KEYS` ML-DSA-65) extends
  read-only lease amortization to SIWA v3 PQ-enrolled (`hybrid_both` / `pq_only`)
  and smart-wallet agents while binding `effectivePolicy`, `pqKeyId`, `siteId`,
  and `receiptJti` so a site never downgrades policy locally.
  """

  alias SiwaServer.Config

  @lease_typ "siwa-read-lease+jws"

  @doc """
  Signs a read-only lease JWS payload when `SIWA_CARD_KEYS` is configured.
  Returns `%{"leaseToken" => ed25519_jws}` (plus `"leaseTokenPq"` when
  `SIWA_CARD_PQ_KEYS` is configured and supported), or `%{}` when card keys are
  unset.
  """
  @spec sign(map()) :: %{String.t() => String.t()}
  def sign(claims) when is_map(claims) do
    case Config.card_keys() do
      [seed | _rest] ->
        %{"leaseToken" => sign_ed25519(seed, claims)}
        |> maybe_attach_pq_lease(claims)

      [] ->
        %{}
    end
  end

  defp maybe_attach_pq_lease(result, claims) do
    case Config.card_pq_keys() do
      [{pub, priv} | _rest] ->
        if :mldsa65 in :crypto.supports(:public_keys) do
          Map.put(result, "leaseTokenPq", sign_mldsa65(pub, priv, claims))
        else
          result
        end

      [] ->
        result
    end
  end

  defp sign_ed25519(seed, claims) do
    {public_key, _seed} = :crypto.generate_key(:eddsa, :ed25519, seed)
    x = encode(public_key)
    kid = :crypto.hash(:sha256, ~s({"crv":"Ed25519","kty":"OKP","x":"#{x}"})) |> encode()
    header = encode(Jason.encode!(%{"alg" => "EdDSA", "typ" => @lease_typ, "kid" => kid}))
    payload = encode(Jason.encode!(claims))
    signature = :crypto.sign(:eddsa, :none, header <> "." <> payload, [seed, :ed25519])
    header <> "." <> payload <> "." <> encode(signature)
  end

  defp sign_mldsa65(pub, priv, claims) do
    pub_b64 = encode(pub)

    kid =
      :crypto.hash(:sha256, ~s({"alg":"ML-DSA-65","kty":"AKP","pub":"#{pub_b64}"})) |> encode()

    header = encode(Jason.encode!(%{"alg" => "ML-DSA-65", "typ" => @lease_typ, "kid" => kid}))
    payload = encode(Jason.encode!(claims))
    signature = :crypto.sign(:mldsa65, :none, header <> "." <> payload, priv)
    header <> "." <> payload <> "." <> encode(signature)
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
