defmodule SiwaServer.HybridReplaySecurityTest do
  use ExUnit.Case, async: false

  alias SiwaServer.PostQuantum.Credentials
  alias SiwaServer.Repo
  alias SiwaServer.Siwa.{HttpVerifier, Wallet}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)

    Application.put_env(
      :siwa_server,
      :siwa,
      orig_siwa
      |> Keyword.put(:wallet_origins, %{"regents" => ["https://regents.sh"]})
      |> Keyword.put(:allow_keyless_verify, true)
    )

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)
    end)

    :ok
  end

  defp mutate_sig1(headers, fun) do
    [sig1_part, sig2_part] = String.split(headers["x-siwa-signature"], ", ", parts: 2)
    "sig1=:" <> rest = sig1_part
    raw = rest |> String.trim_trailing(":") |> Base.decode64!()
    new_sig1 = "sig1=:" <> Base.encode64(fun.(raw)) <> ":"
    Map.put(headers, "x-siwa-signature", "#{new_sig1}, #{sig2_part}")
  end

  test "blocks SIWA v3 hybrid_both replay even when sig1 v-byte is mutated" do
    assert Credentials.runtime_supported?()

    eth_priv = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(eth_priv)
    <<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
    eth_addr = "0x" <> Base.encode16(addr_bytes, case: :lower)

    ecc_signer =
      Siwa.LocalSigner.from_private_key(
        "0x" <> Base.encode16(eth_priv, case: :lower),
        "0x04" <> Base.encode16(xy, case: :lower),
        address: eth_addr
      )

    sign_eip191 = fn text ->
      digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
      {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, eth_priv)
      "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
    end

    {pq_pub, pq_priv} = :crypto.generate_key(:mldsa65, [])

    {:ok, %{"data" => ch}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pq_pub)
      })

    pq_sig = :crypto.sign(:mldsa65, :none, ch["pqSigningPrefix"] <> ch["message"], pq_priv)

    {:ok, %{"code" => "pq_credential_enrolled"}} =
      Credentials.enroll(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "pq_key_id" => ch["pqKeyId"],
        "nonce" => ch["nonce"],
        "message" => ch["message"],
        "ecc_signature" => sign_eip191.(ch["message"]),
        "pq_signature" => Base.encode64(pq_sig)
      })

    {:ok, %{"data" => nonce_data}} =
      Wallet.issue_nonce(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents"
      })

    {:ok, %{"data" => v_data}} =
      Wallet.verify(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sign_eip191.(nonce_data["message"])
      })

    session = %{
      receipt: v_data["receipt"],
      key_id: v_data["keyId"],
      wallet_address: eth_addr,
      chain_id: 8453
    }

    {:ok, req} =
      Siwa.HybridRequestAuth.sign_request(
        %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
        session,
        policy: :hybrid_both,
        ecc_signer: ecc_signer,
        pq_private_key: pq_priv,
        pq_key_id: ch["pqKeyId"]
      )

    params = %{
      "method" => "GET",
      "path" => "/api/hello",
      "authority" => "regents.sh",
      "headers" => req.headers
    }

    # First presentation succeeds
    assert {:ok, %{"code" => "http_envelope_valid"}} = HttpVerifier.verify(params, "regents")

    # Mutating v from 27->0 or 28->1 MUST still be blocked with 409 request_replayed
    alt_v_headers =
      mutate_sig1(req.headers, fn <<r_s::binary-size(64), v>> ->
        alt_v = if v >= 27, do: v - 27, else: v + 27
        r_s <> <<alt_v>>
      end)

    assert {:error, {409, "request_replayed", _}} =
             HttpVerifier.verify(%{params | "headers" => alt_v_headers}, "regents")

    # Mutating v to EIP-155 value (35/36) MUST fail EOA recovery (never accepted as EOA).
    # With no chain RPC configured in test, WalletSignature's ERC-1271 fallback returns 502;
    # direct EOA verification fails closed with :signature_invalid.
    eip155_headers =
      mutate_sig1(req.headers, fn <<r_s::binary-size(64), v>> ->
        rec_id = if v >= 27, do: v - 27, else: v
        r_s <> <<35 + rec_id>>
      end)

    assert {:error, {status, _code, _msg}} =
             HttpVerifier.verify(%{params | "headers" => eip155_headers}, "regents")

    assert status in [401, 502]

    assert {:error, :signature_invalid} ==
             Siwa.HybridRequestAuth.verify_request(
               %{
                 method: "GET",
                 path: "/api/hello",
                 authority: "regents.sh",
                 headers: eip155_headers
               },
               agent_policy: :hybrid_both,
               high_water_policy: :hybrid_both,
               pq_public_key: pq_pub,
               expected_pq_key_id: ch["pqKeyId"],
               expected_key_id: eth_addr,
               expected_wallet: eth_addr,
               expected_chain_id: 8453,
               authorities: ["regents.sh"]
             )
  end
end
