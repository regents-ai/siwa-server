defmodule SiwaServer.RpcBulkheadTest do
  use ExUnit.Case, async: false

  alias SiwaServer.{Ethereum, Repo, RpcBulkhead}
  alias SiwaServer.Siwa.{HttpVerifier, Wallet}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig = Application.get_env(:siwa_server, :rpc_bulkhead_max_concurrent)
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

      if is_nil(orig) do
        Application.delete_env(:siwa_server, :rpc_bulkhead_max_concurrent)
      else
        Application.put_env(:siwa_server, :rpc_bulkhead_max_concurrent, orig)
      end
    end)

    :ok
  end

  test "caps concurrent RPC slots, fails closed when saturated, and never leaks counts on raise" do
    Application.put_env(:siwa_server, :rpc_bulkhead_max_concurrent, 2)
    assert RpcBulkhead.in_flight() == 0

    parent = self()

    holders =
      for i <- 1..2 do
        spawn_link(fn ->
          RpcBulkhead.with_slot(fn ->
            send(parent, {:entered, i})

            receive do
              :release -> :ok
            end
          end)
        end)
      end

    assert_receive {:entered, 1}
    assert_receive {:entered, 2}
    assert RpcBulkhead.in_flight() == 2

    # 3rd concurrent caller fails closed with :rpc_bulkhead_saturated
    assert {:error, :rpc_bulkhead_saturated} == RpcBulkhead.with_slot(fn -> :never_runs end)

    # Ethereum.verify_signature fails closed with :rpc_bulkhead_saturated for smart-wallet sigs
    smart_sig = "0x" <> Base.encode16(:binary.copy(<<0x11>>, 80), case: :lower)

    assert {:error, :rpc_bulkhead_saturated} ==
             Ethereum.verify_signature(
               "0x1111111111111111111111111111111111111111",
               "hello",
               smart_sig,
               8453
             )

    # Local EOA signatures still succeed without touching the RPC bulkhead!
    priv = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(priv)
    <<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
    addr = "0x" <> Base.encode16(addr_bytes, case: :lower)
    digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n5hello")
    {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, priv)
    eoa_sig = "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
    assert {:ok, :eoa_recovery} == Ethereum.verify_signature(addr, "hello", eoa_sig, 8453)

    Enum.each(holders, &send(&1, :release))

    # Wait briefly for holders to exit and release slots
    Process.sleep(20)
    assert RpcBulkhead.in_flight() == 0

    # Raising inside with_slot still decrements counter cleanly
    assert_raise RuntimeError, "boom", fn ->
      RpcBulkhead.with_slot(fn -> raise "boom" end)
    end

    assert RpcBulkhead.in_flight() == 0
  end

  test "HttpVerifier returns 503 rpc_verification_saturated when bulkhead is saturated" do
    Application.put_env(:siwa_server, :rpc_bulkhead_max_concurrent, 1)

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

    {:ok, %{"data" => nonce_data}} =
      Wallet.issue_nonce(%{"wallet_address" => addr, "chain_id" => 8453, "audience" => "regents"})

    {:ok, sig} = Siwa.LocalSigner.sign_message(signer, nonce_data["message"])

    {:ok, %{"data" => v_data}} =
      Wallet.verify(%{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sig
      })

    session = %{
      receipt: v_data["receipt"],
      key_id: v_data["keyId"],
      wallet_address: addr,
      chain_id: 8453
    }

    {:ok, req} =
      Siwa.RequestAuth.sign_request(
        %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
        session,
        signer
      )

    # Replace signature with an 80-byte smart-wallet payload to force the RPC verification path
    smart_hdr = "sig1=:" <> Base.encode64(:binary.copy(<<0x22>>, 80)) <> ":"
    smart_headers = Map.put(req.headers, "x-siwa-signature", smart_hdr)

    parent = self()

    holder =
      spawn_link(fn ->
        RpcBulkhead.with_slot(fn ->
          send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked

    assert {:error, {503, "rpc_verification_saturated", _}} =
             HttpVerifier.verify(
               %{
                 "method" => "GET",
                 "path" => "/api/hello",
                 "authority" => "regents.sh",
                 "headers" => smart_headers
               },
               "regents"
             )

    send(holder, :release)
    Process.sleep(20)
    assert RpcBulkhead.in_flight() == 0
  end
end
