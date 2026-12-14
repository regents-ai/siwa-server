defmodule SiwaServer.CloakPairingParityTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias SiwaServer.{Customers, Repo, RpcBulkhead}
  alias SiwaServer.PostQuantum.Credentials
  alias SiwaServer.Siwa.HttpVerifier

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)
    orig_bulkhead = Application.get_env(:siwa_server, :rpc_bulkhead_max_concurrent)

    Application.put_env(
      :siwa_server,
      :siwa,
      orig_siwa
      |> Keyword.put(:wallet_origins, %{"regents" => ["https://regents.sh"]})
      |> Keyword.put(:allow_keyless_verify, false)
    )

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)

      if is_nil(orig_bulkhead) do
        Application.delete_env(:siwa_server, :rpc_bulkhead_max_concurrent)
      else
        Application.put_env(:siwa_server, :rpc_bulkhead_max_concurrent, orig_bulkhead)
      end
    end)

    :ok
  end

  defp generate_wallet do
    priv = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(priv)
    <<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
    addr = "0x" <> Base.encode16(addr_bytes, case: :lower)

    signer =
      Siwa.LocalSigner.from_private_key(
        "0x" <> Base.encode16(priv, case: :lower),
        "0x04" <> Base.encode16(xy, case: :lower),
        address: addr
      )

    {priv, addr, signer}
  end

  defp sign_eip191(priv, text) do
    digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
    {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, priv)
    "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
  end

  defp post_json(path, body, extra_headers \\ []) do
    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> then(fn c ->
        Enum.reduce(extra_headers, c, fn {k, v}, acc -> put_req_header(acc, k, v) end)
      end)
      |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  test "supports Cloak 3-field SIWA pairing wire flow over HTTP endpoints with keyed site auth" do
    # Provision internal regents site + live Bearer key (matching production SIWA_ALLOW_KEYLESS_VERIFY=false).
    server_key = Customers.issue_internal_site_key!("regents")
    {priv, addr, signer} = generate_wallet()

    # Step 1 (Cloak siwa_identity.rs): POST /api/shared/siwa/wallet/nonce
    {200, %{"code" => "nonce_issued", "data" => nonce_data}} =
      post_json("/api/shared/siwa/wallet/nonce", %{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "audience" => "regents"
      })

    assert is_binary(nonce_data["nonce"])
    assert is_binary(nonce_data["message"])

    # Step 2 (Cloak siwa_identity.rs): EIP-191 personal_sign -> POST /api/shared/siwa/wallet/verify
    {200, %{"code" => "wallet_verified", "data" => verify_data}} =
      post_json("/api/shared/siwa/wallet/verify", %{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sign_eip191(priv, nonce_data["message"])
      })

    assert is_binary(verify_data["receipt"])
    assert verify_data["keyId"] == addr
    assert is_binary(verify_data["receiptExpiresAt"])

    # Step 3 (Cloak siwa_identity.rs): RFC 9421 signed POST /api/agents/v1/pair with exact 3-field JSON body
    pair_body =
      Jason.encode!(%{"code" => "PAIR-1234-ABCD", "name" => "Cloak Agent", "harness" => "other"})

    body_digest = Siwa.RequestAuth.content_digest_for_body(pair_body)

    session = %{
      receipt: verify_data["receipt"],
      key_id: verify_data["keyId"],
      wallet_address: addr,
      chain_id: 8453
    }

    {:ok, signed_req} =
      Siwa.RequestAuth.sign_request(
        %{
          method: "POST",
          path: "/api/agents/v1/pair",
          authority: "regents.sh",
          body: pair_body,
          headers: %{}
        },
        session,
        signer
      )

    http_verify_body = %{
      "method" => "POST",
      "path" => "/api/agents/v1/pair",
      "authority" => "regents.sh",
      "headers" => signed_req.headers,
      "body_digest" => body_digest
    }

    # Keyless call is rejected when SIWA_ALLOW_KEYLESS_VERIFY=false.
    {401, %{"error" => %{"code" => "site_key_required"}}} =
      post_json("/api/shared/siwa/http-verify", http_verify_body, [
        {"x-siwa-audience", "regents"}
      ])

    # Tampered body digest fails closed with 401 http_body_binding_invalid (and does NOT consume replay!).
    tampered_digest =
      Siwa.RequestAuth.content_digest_for_body(
        Jason.encode!(%{"code" => "PAIR-1234-ABCD", "name" => "Evil Agent", "harness" => "other"})
      )

    {401, %{"error" => %{"code" => "http_body_binding_invalid"}}} =
      post_json(
        "/api/shared/siwa/http-verify",
        %{http_verify_body | "body_digest" => tampered_digest},
        [
          {"authorization", "Bearer #{server_key}"},
          {"x-siwa-audience", "regents"}
        ]
      )

    # Genuine Cloak 3-field pairing request verifies cleanly via keyed site verification.
    {200, %{"code" => "http_envelope_valid", "data" => verified}} =
      post_json("/api/shared/siwa/http-verify", http_verify_body, [
        {"authorization", "Bearer #{server_key}"},
        {"x-siwa-audience", "regents"}
      ])

    assert verified["verified"] == true
    assert verified["subject"] == "eip155:8453:#{addr}"
    assert verified["effectivePolicy"] == "ecc_only"
    assert verified["usage"]["activeThisPeriod"] == true
    assert verified["usage"]["newThisPeriod"] == true
    assert "content-digest" in verified["coveredComponents"]

    # Replaying the exact same pairing envelope fails closed with 409 request_replayed.
    {409, %{"error" => %{"code" => "request_replayed"}}} =
      post_json("/api/shared/siwa/http-verify", http_verify_body, [
        {"authorization", "Bearer #{server_key}"},
        {"x-siwa-audience", "regents"}
      ])
  end

  test "SIWA v3 hybrid_both rejects sig2-only request without touching RpcBulkhead" do
    assert Credentials.runtime_supported?()
    Application.put_env(:siwa_server, :rpc_bulkhead_max_concurrent, 1)

    server_key = Customers.issue_internal_site_key!("regents")
    {eth_priv, eth_addr, _signer} = generate_wallet()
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
        "ecc_signature" => sign_eip191(eth_priv, ch["message"]),
        "pq_signature" => Base.encode64(pq_sig)
      })

    {200, %{"data" => nonce_data}} =
      post_json("/api/shared/siwa/wallet/nonce", %{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents"
      })

    {200, %{"data" => v_data}} =
      post_json("/api/shared/siwa/wallet/verify", %{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sign_eip191(eth_priv, nonce_data["message"])
      })

    session = %{
      receipt: v_data["receipt"],
      key_id: v_data["keyId"],
      wallet_address: eth_addr,
      chain_id: 8453
    }

    # Sign as pq_only (no sig1) even though the enrolled subject policy is hybrid_both.
    {:ok, pq_only_req} =
      Siwa.HybridRequestAuth.sign_request(
        %{method: "GET", path: "/api/agents/v1/whoami", authority: "regents.sh", headers: %{}},
        session,
        policy: :pq_only,
        pq_private_key: pq_priv,
        pq_key_id: ch["pqKeyId"]
      )

    # Saturate RpcBulkhead completely so any touch would return 503 rpc_verification_saturated.
    parent = self()

    holder =
      spawn_link(fn ->
        RpcBulkhead.with_slot(fn ->
          send(parent, :bulkhead_full)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :bulkhead_full

    assert {:error, {401, "signature_invalid", _}} =
             HttpVerifier.verify_for_key(
               %{
                 "method" => "GET",
                 "path" => "/api/agents/v1/whoami",
                 "authority" => "regents.sh",
                 "headers" => pq_only_req.headers
               },
               server_key,
               "regents"
             )

    send(holder, :release)
    Process.sleep(20)
    assert RpcBulkhead.in_flight() == 0
  end

  test "lowercase get method still receives read-only lease when requested" do
    server_key = Customers.issue_internal_site_key!("regents")
    {eth_priv, eth_addr, signer} = generate_wallet()

    {200, %{"data" => nonce_data}} =
      post_json("/api/shared/siwa/wallet/nonce", %{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents"
      })

    {200, %{"data" => v_data}} =
      post_json("/api/shared/siwa/wallet/verify", %{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sign_eip191(eth_priv, nonce_data["message"])
      })

    session = %{
      receipt: v_data["receipt"],
      key_id: v_data["keyId"],
      wallet_address: eth_addr,
      chain_id: 8453
    }

    {:ok, signed_req} =
      Siwa.RequestAuth.sign_request(
        %{method: "get", path: "/api/agents/v1/whoami", authority: "regents.sh", headers: %{}},
        session,
        signer
      )

    assert {:ok, %{"code" => "http_envelope_valid", "data" => data}} =
             HttpVerifier.verify_for_key(
               %{
                 "method" => "get",
                 "path" => "/api/agents/v1/whoami",
                 "authority" => "regents.sh",
                 "headers" => signed_req.headers,
                 "lease" => true
               },
               server_key,
               "regents"
             )

    assert is_binary(data["leaseExpiresAt"])
  end
end
