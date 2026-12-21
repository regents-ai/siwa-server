defmodule SiwaServer.AgentConformanceTest do
  use ExUnit.Case, async: false

  alias SiwaServer.{Billing, ControlPlane, Repo}
  alias SiwaServer.PostQuantum.Credentials
  alias SiwaServer.Siwa.{HttpVerifier, Wallet}

  @moduletag tmp_dir: "siwa-conformance"
  @clients [{"python3", "siwa_agent.py"}, {"node", "siwa-agent.mjs"}]
  @vectors_path Path.expand("../fixtures/agent_conformance_vectors.json", __DIR__)

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    :ok
  end

  defp load_vectors, do: @vectors_path |> File.read!() |> Jason.decode!()

  defp generate_wallet do
    priv = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(priv)
    <<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
    addr = "0x" <> Base.encode16(addr_bytes, case: :lower)

    sign_eip191 = fn text ->
      digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
      {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, priv)
      "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
    end

    %{priv: priv, address: addr, sign_eip191: sign_eip191}
  end

  # Starts a tiny loopback TCP signer inside the test VM so both `siwa_agent.py`
  # and `siwa-agent.mjs` can exercise real secp256k1 EIP-191 signing via
  # `use-wallet --signer` without needing external `eth_account` or `viem` installs.
  defp start_loopback_signer(tmp_dir, sign_fun) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        {:ip, {127, 0, 0, 1}},
        {:packet, :raw},
        {:active, false},
        {:exit_on_close, false}
      ])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn_link(fn ->
        accept_loop(listen, sign_fun)
      end)

    on_exit(fn ->
      Process.unlink(pid)
      Process.exit(pid, :shutdown)
      :gen_tcp.close(listen)
    end)

    script_path = Path.join(tmp_dir, "test_signer.py")

    File.write!(script_path, """
    #!/usr/bin/env python3
    import os, socket
    msg = os.environ["SIWA_MESSAGE"].encode("utf-8")
    with socket.create_connection(("127.0.0.1", #{port}), timeout=5) as s:
        s.sendall(msg)
        s.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            data = s.recv(4096)
            if not data:
                break
            chunks.append(data)
    print(b"".join(chunks).decode("ascii").strip())
    """)

    File.chmod!(script_path, 0o755)
    "python3 #{script_path}"
  end

  defp accept_loop(listen, sign_fun) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        msg = recv_all(sock, [])
        sig = sign_fun.(msg)
        :ok = :gen_tcp.send(sock, sig <> "\n")
        :gen_tcp.close(sock)
        accept_loop(listen, sign_fun)

      {:error, :closed} ->
        :ok
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, chunk} -> recv_all(sock, [chunk | acc])
      {:error, :closed} -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp issue_receipt(wallet, audience, chain_id) do
    {:ok, %{"data" => nonce_data}} =
      Wallet.issue_nonce(%{
        "wallet_address" => wallet.address,
        "chain_id" => chain_id,
        "audience" => audience
      })

    {:ok, %{"data" => verified}} =
      Wallet.verify(%{
        "wallet_address" => wallet.address,
        "chain_id" => chain_id,
        "audience" => audience,
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => wallet.sign_eip191.(nonce_data["message"])
      })

    verified
  end

  defp setup_sandbox_site(audience, origin) do
    did = "did:privy:conformance-#{System.unique_integer([:positive])}"
    {:ok, _customer} = ControlPlane.create_customer(did, %{"name" => "Conformance Co"})

    {:ok, site} =
      ControlPlane.create_site(did, %{
        "name" => "Conformance Site",
        "audience" => audience,
        "environment" => "sandbox",
        "origins" => [origin]
      })

    {:ok, {site_key, _cred}} = ControlPlane.create_key(did, site.id)
    {site, site_key}
  end

  defp write_agent_home(home, wallet, signer_cmd, audience, chain_id, receipt_data, pq_key \\ nil) do
    File.mkdir_p!(Path.join(home, "receipts"))

    File.write!(
      Path.join(home, "key.json"),
      Jason.encode!(%{
        "address" => wallet.address,
        "signer" => signer_cmd,
        "chain_id" => chain_id
      })
    )

    File.write!(
      Path.join([home, "receipts", "#{audience}.json"]),
      Jason.encode!(%{
        "audience" => audience,
        "address" => wallet.address,
        "chain_id" => chain_id,
        "receipt" => receipt_data["receipt"],
        "key_id" => receipt_data["keyId"],
        "receipt_expires_at" => receipt_data["receiptExpiresAt"]
      })
    )

    if pq_key do
      File.write!(Path.join(home, "pq_key.json"), Jason.encode!(pq_key))
    end
  end

  defp run_client({runtime, file}, home, args) do
    script = Path.expand("../../priv/static/agent/#{file}", __DIR__)

    System.cmd(runtime, [script | args],
      env: [{"SIWA_AGENT_HOME", home}, {"SIWA_BROKER", "offline:"}],
      stderr_to_stdout: true
    )
  end

  test "Python and Node agent CLIs match conformance vectors and pass live HttpVerifier", %{
    tmp_dir: tmp_dir
  } do
    spec = load_vectors()
    audience = spec["audience"]
    origin = spec["origin"]
    authority = spec["authority"]
    chain_id = spec["chain_id"]

    wallet = generate_wallet()
    signer_cmd = start_loopback_signer(tmp_dir, wallet.sign_eip191)
    {_site, site_key} = setup_sandbox_site(audience, origin)
    receipt = issue_receipt(wallet, audience, chain_id)

    home = Path.join(tmp_dir, "v2_home")
    write_agent_home(home, wallet, signer_cmd, audience, chain_id, receipt)

    for vector <- spec["vectors"] do
      cli_args =
        ["headers", vector["method"], vector["url"], "--handle", audience] ++
          if(is_binary(vector["body"]), do: ["--body", vector["body"]], else: [])

      outputs =
        Map.new(@clients, fn {runtime, _file} = client ->
          assert {stdout, 0} = run_client(client, home, cli_args)
          {runtime, Jason.decode!(stdout)}
        end)

      py_headers = outputs["python3"]
      js_headers = outputs["node"]

      # Both clients must emit identical identity headers and identical content-digest.
      for h <- ~w(x-siwa-receipt x-key-id x-agent-wallet-address x-agent-chain-id) do
        assert py_headers[h] == js_headers[h], "header #{h} differed on #{vector["id"]}"
      end

      if is_binary(vector["body"]) do
        expected_digest = Siwa.RequestAuth.content_digest_for_body(vector["body"])
        assert expected_digest == vector["expected_content_digest"]
        assert py_headers["content-digest"] == expected_digest
        assert js_headers["content-digest"] == expected_digest
      else
        refute Map.has_key?(py_headers, "content-digest")
        refute Map.has_key?(js_headers, "content-digest")
      end

      # Both Python and Node envelopes must verify cleanly against live Elixir HttpVerifier
      # and reject replays with 409 request_replayed.
      for {_runtime, headers} <- outputs do
        params =
          %{
            "method" => vector["method"],
            "path" => vector["path"],
            "authority" => authority,
            "headers" => headers
          }
          |> then(fn p ->
            if is_binary(vector["body"]),
              do:
                Map.put(
                  p,
                  "body_digest",
                  Siwa.RequestAuth.content_digest_for_body(vector["body"])
                ),
              else: p
          end)

        assert {:ok, %{"code" => "http_envelope_valid", "data" => data}} =
                 HttpVerifier.verify_for_key(params, site_key, audience)

        assert data["verified"] == true
        assert data["walletAddress"] == wallet.address
        assert data["effectivePolicy"] == "ecc_only"

        assert {:error, {409, "request_replayed", _}} =
                 HttpVerifier.verify_for_key(params, site_key, audience)
      end
    end
  end

  test "Node 25+ native ML-DSA-65 hybrid envelope matches Elixir HttpVerifier SIWA v3", %{
    tmp_dir: tmp_dir
  } do
    assert Credentials.runtime_supported?()
    spec = load_vectors()
    audience = spec["audience"]
    origin = spec["origin"]
    authority = spec["authority"]
    chain_id = spec["chain_id"]

    wallet = generate_wallet()
    signer_cmd = start_loopback_signer(tmp_dir, wallet.sign_eip191)
    {_site, site_key} = setup_sandbox_site(audience, origin)
    receipt = issue_receipt(wallet, audience, chain_id)

    seed = Base.decode16!(spec["pq_seed_hex"], case: :lower)

    # Derive the ML-DSA-65 public key using Node 25+ native crypto from the exact 32-byte seed,
    # enroll it in Elixir PostQuantum.Credentials, and verify `siwa-agent.mjs` hybrid signing.
    {pub_b64, 0} =
      System.cmd("node", [
        "-e",
        """
        const crypto = require("crypto");
        const seed = Buffer.from("#{spec["pq_seed_hex"]}", "hex");
        const pkcs8 = Buffer.concat([
          Buffer.from("3032020100300b06096086480165030403120420", "hex"),
          seed
        ]);
        const priv = crypto.createPrivateKey({ key: pkcs8, format: "der", type: "pkcs8" });
        const pubDer = crypto.createPublicKey(priv).export({ format: "der", type: "spki" });
        const rawPub = pubDer.subarray(pubDer.length - 1952);
        process.stdout.write(rawPub.toString("base64"));
        """
      ])

    pq_pub = Base.decode64!(String.trim(pub_b64))
    assert byte_size(pq_pub) == 1_952

    {:ok, %{"data" => ch}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => wallet.address,
        "chain_id" => chain_id,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pq_pub)
      })

    {pq_sig_b64, 0} =
      System.cmd("node", [
        "-e",
        """
        const crypto = require("crypto");
        const seed = Buffer.from("#{spec["pq_seed_hex"]}", "hex");
        const pkcs8 = Buffer.concat([
          Buffer.from("3032020100300b06096086480165030403120420", "hex"),
          seed
        ]);
        const priv = crypto.createPrivateKey({ key: pkcs8, format: "der", type: "pkcs8" });
        const msg = Buffer.from(#{Jason.encode!(ch["pqSigningPrefix"] <> ch["message"])}, "utf8");
        process.stdout.write(crypto.sign(null, msg, priv).toString("base64"));
        """
      ])

    {:ok, %{"code" => "pq_credential_enrolled"}} =
      Credentials.enroll(%{
        "wallet_address" => wallet.address,
        "chain_id" => chain_id,
        "pq_key_id" => ch["pqKeyId"],
        "nonce" => ch["nonce"],
        "message" => ch["message"],
        "ecc_signature" => wallet.sign_eip191.(ch["message"]),
        "pq_signature" => String.trim(pq_sig_b64)
      })

    home = Path.join(tmp_dir, "v3_home")

    write_agent_home(home, wallet, signer_cmd, audience, chain_id, receipt, %{
      "algorithm" => "mldsa65",
      "pq_key_id" => ch["pqKeyId"],
      "public_key_b64" => Base.encode64(pq_pub),
      "seed_b64" => Base.encode64(seed),
      "wallet_address" => wallet.address,
      "chain_id" => chain_id,
      "policy" => "hybrid_both"
    })

    body = ~s({"mode":"hybrid-v3"})

    assert {stdout, 0} =
             run_client({"node", "siwa-agent.mjs"}, home, [
               "headers",
               "POST",
               "#{origin}/v1/pq-check",
               "--body",
               body,
               "--handle",
               audience
             ])

    headers = Jason.decode!(stdout)
    assert headers["x-siwa-pq-key-id"] == ch["pqKeyId"]
    assert headers["x-siwa-signature"] =~ "sig1=:"
    assert headers["x-siwa-signature"] =~ "sig2=:"

    params = %{
      "method" => "POST",
      "path" => "/v1/pq-check",
      "authority" => authority,
      "headers" => headers,
      "body_digest" => Siwa.RequestAuth.content_digest_for_body(body)
    }

    assert {:ok, %{"code" => "http_envelope_valid", "data" => data}} =
             HttpVerifier.verify_for_key(params, site_key, audience)

    assert data["effectivePolicy"] == "hybrid_both"
    assert data["pqKeyId"] == ch["pqKeyId"]

    # Classical-only downgrade must be refused once PQ is enrolled.
    downgrade_home = Path.join(tmp_dir, "v3_downgrade_home")
    write_agent_home(downgrade_home, wallet, signer_cmd, audience, chain_id, receipt, nil)

    assert {v2_stdout, 0} =
             run_client({"python3", "siwa_agent.py"}, downgrade_home, [
               "headers",
               "GET",
               "#{origin}/v1/pq-check",
               "--handle",
               audience
             ])

    assert {:error, {401, "algorithm_downgrade_refused", _}} =
             HttpVerifier.verify_for_key(
               %{
                 "method" => "GET",
                 "path" => "/v1/pq-check",
                 "authority" => authority,
                 "headers" => Jason.decode!(v2_stdout)
               },
               site_key,
               audience
             )
  end

  test "both CLIs match on whoami stray-file handling, bad-argument errors, and Cloak guidance",
       %{
         tmp_dir: tmp_dir
       } do
    spec = load_vectors()
    wallet = generate_wallet()
    {_site, _site_key} = setup_sandbox_site(spec["audience"], spec["origin"])
    receipt = issue_receipt(wallet, spec["audience"], spec["chain_id"])
    home = Path.join(tmp_dir, "parity_home")
    write_agent_home(home, wallet, "echo 0x00", spec["audience"], spec["chain_id"], receipt)

    # Plant stray files (.DS_Store & corrupt json) in receipts/ that must never crash whoami.
    File.write!(Path.join([home, "receipts", ".DS_Store"]), <<0, 1, 2, 3>>)
    File.write!(Path.join([home, "receipts", "broken.json"]), "{not-json")

    whoami_outputs =
      for client <- @clients do
        assert {out, 0} = run_client(client, home, ["whoami"])
        Jason.decode!(out)
      end

    assert Enum.at(whoami_outputs, 0) == Enum.at(whoami_outputs, 1)
    assert hd(whoami_outputs)["address"] == wallet.address
    assert length(hd(whoami_outputs)["signed_in"]) == 1

    # Malformed --header and whitespace URLs must fail cleanly with exit code 2 and JSON error.
    for client <- @clients do
      assert {err_hdr, 2} =
               run_client(client, home, [
                 "request",
                 "GET",
                 "http://localhost:4100/ok",
                 "--handle",
                 spec["audience"],
                 "--header",
                 "NoEqualsHere"
               ])

      assert %{"error" => _} = Jason.decode!(err_hdr)

      assert {err_url, 2} =
               run_client(client, home, [
                 "headers",
                 "GET",
                 "http://localhost:4100/has space",
                 "--handle",
                 spec["audience"]
               ])

      assert %{"error" => _} = Jason.decode!(err_url)

      assert {help, 0} = run_client(client, home, ["--help"])
      assert help =~ "cloak siwa"
    end

    # Ensure Billing module still loads cleanly alongside conformance suite
    assert "active" in Billing.working_statuses()
  end
end
