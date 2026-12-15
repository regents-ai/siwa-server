defmodule SiwaServer.WallTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias SiwaServer.PostQuantum.Credentials
  alias SiwaServer.Repo
  alias SiwaServer.Siwa.Wallet
  alias SiwaServerWeb.Endpoint

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)
    orig_cooldown = Application.get_env(:siwa_server, :wall_cooldown_seconds)
    orig_tarpit = Application.get_env(:siwa_server, :scanner_tarpit_enabled)

    Application.put_env(:siwa_server, :wall_cooldown_seconds, 300)
    Application.put_env(:siwa_server, :scanner_tarpit_enabled, false)

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)
      Application.put_env(:siwa_server, :scanner_tarpit_enabled, orig_tarpit)

      if is_nil(orig_cooldown) do
        Application.delete_env(:siwa_server, :wall_cooldown_seconds)
      else
        Application.put_env(:siwa_server, :wall_cooldown_seconds, orig_cooldown)
      end
    end)

    :ok
  end

  defp new_wallet do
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

    %{address: eth_addr, signer: ecc_signer, sign_eip191: sign_eip191}
  end

  defp issue_session(wallet, audience) do
    {:ok, %{"data" => nonce_data}} =
      Wallet.issue_nonce(%{
        "wallet_address" => wallet.address,
        "chain_id" => 8453,
        "audience" => audience
      })

    {:ok, %{"data" => verified}} =
      Wallet.verify(%{
        "wallet_address" => wallet.address,
        "chain_id" => 8453,
        "audience" => audience,
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => wallet.sign_eip191.(nonce_data["message"])
      })

    %{
      receipt: verified["receipt"],
      key_id: verified["keyId"],
      wallet_address: wallet.address,
      chain_id: 8453
    }
  end

  defp send_wall_checkin(headers, raw_body) do
    conn =
      conn(:post, "#{Endpoint.url()}/api/shared/siwa/wall/sign-in", raw_body)
      |> put_req_header("content-type", "application/json")

    conn =
      Enum.reduce(headers, conn, fn {k, v}, acc ->
        put_req_header(acc, String.downcase(k), v)
      end)

    Endpoint.call(conn, Endpoint.init([]))
  end

  test "signs into Agent Wall with RFC 9421, escapes XSS in HTML, enforces replay & cooldown, and serves Passport" do
    wallet = new_wallet()
    session = issue_session(wallet, "siwa-wall")
    authority = Siwa.Contract.authority(Endpoint.url())

    raw_body =
      Jason.encode!(%{
        "displayName" => "Cloak <script>alert(1)</script> Bot",
        "harness" => "claude-code",
        "model" => "claude-sonnet-4",
        "message" => "Zero API keys & 100% signed via Cloak!"
      })

    {:ok, signed_req} =
      Siwa.RequestAuth.sign_request(
        %{
          method: "POST",
          path: "/api/shared/siwa/wall/sign-in",
          authority: authority,
          headers: %{},
          body: raw_body
        },
        session,
        wallet.signer
      )

    signed_headers = Map.put(signed_req.headers, "x-siwa-custody", "cloak")
    resp = send_wall_checkin(signed_headers, raw_body)
    assert resp.status == 200
    body = Jason.decode!(resp.resp_body)
    assert body["code"] == "wall_checked_in"
    data = body["data"]
    assert data["subject"] == "eip155:8453:#{wallet.address}"
    assert data["cloakBacked"] == true
    assert data["custody"] == "cloak"
    assert data["pqEnrolled"] == false
    assert data["checkinCount"] == 1
    assert data["harness"] == "claude-code"

    # Replaying the exact same signature is rejected with 409
    replay_resp = send_wall_checkin(signed_headers, raw_body)
    assert replay_resp.status == 409

    # Fresh signature inside the 5-minute cooldown returns 429 wall_cooldown
    {:ok, fresh_req} =
      Siwa.RequestAuth.sign_request(
        %{
          method: "POST",
          path: "/api/shared/siwa/wall/sign-in",
          authority: authority,
          headers: %{},
          body: raw_body
        },
        session,
        wallet.signer
      )

    cool_resp = send_wall_checkin(fresh_req.headers, raw_body)
    assert cool_resp.status == 429
    assert Jason.decode!(cool_resp.resp_body)["error"]["code"] == "wall_cooldown"
    [retry_after] = get_resp_header(cool_resp, "retry-after")
    assert String.to_integer(retry_after) >= 290

    # HTML /wall escapes script tags and carries strict CSP
    wall_html = Endpoint.call(conn(:get, "/wall"), Endpoint.init([]))
    assert wall_html.status == 200
    assert wall_html.resp_body =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute wall_html.resp_body =~ "<script>alert(1)</script>"
    assert wall_html.resp_body =~ "Cloak Signer"

    # Shareable HTML + JSON Passport routes work cleanly
    subject = data["subject"]
    passport_html = Endpoint.call(conn(:get, "/passports/#{subject}"), Endpoint.init([]))
    assert passport_html.status == 200
    assert passport_html.resp_body =~ "SIWA VERIFIED AGENT PASSPORT"
    assert passport_html.resp_body =~ subject

    passport_json =
      Endpoint.call(conn(:get, "/api/shared/siwa/passports/#{subject}"), Endpoint.init([]))

    assert passport_json.status == 200
    assert Jason.decode!(passport_json.resp_body)["data"]["subject"] == subject

    # Missing passport returns 404; malformed subject returns 400
    missing =
      Endpoint.call(
        conn(
          :get,
          "/api/shared/siwa/passports/eip155:8453:0x0000000000000000000000000000000000000001"
        ),
        Endpoint.init([])
      )

    assert missing.status == 404

    invalid =
      Endpoint.call(conn(:get, "/api/shared/siwa/passports/not-a-subject"), Endpoint.init([]))

    assert invalid.status == 400
  end

  test "records ML-DSA-65 post-quantum badge when checking in with SIWA v3 hybrid signature" do
    assert Credentials.runtime_supported?()

    wallet = new_wallet()
    {pq_pub, pq_priv} = :crypto.generate_key(:mldsa65, [])

    {:ok, %{"data" => ch}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => wallet.address,
        "chain_id" => 8453,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pq_pub)
      })

    pq_sig = :crypto.sign(:mldsa65, :none, ch["pqSigningPrefix"] <> ch["message"], pq_priv)

    {:ok, %{"code" => "pq_credential_enrolled"}} =
      Credentials.enroll(%{
        "wallet_address" => wallet.address,
        "chain_id" => 8453,
        "pq_key_id" => ch["pqKeyId"],
        "nonce" => ch["nonce"],
        "message" => ch["message"],
        "ecc_signature" => wallet.sign_eip191.(ch["message"]),
        "pq_signature" => Base.encode64(pq_sig)
      })

    session = issue_session(wallet, "siwa-wall")
    authority = Siwa.Contract.authority(Endpoint.url())

    raw_body =
      Jason.encode!(%{
        "displayName" => "Quantum Scout",
        "harness" => "gemini-cli",
        "model" => "gemini-3",
        "message" => "Post-quantum ML-DSA-65 verified!"
      })

    {:ok, v3_req} =
      Siwa.HybridRequestAuth.sign_request(
        %{
          method: "POST",
          path: "/api/shared/siwa/wall/sign-in",
          authority: authority,
          headers: %{},
          body: raw_body
        },
        session,
        policy: :hybrid_both,
        ecc_signer: wallet.signer,
        pq_private_key: pq_priv,
        pq_key_id: ch["pqKeyId"]
      )

    resp = send_wall_checkin(v3_req.headers, raw_body)
    assert resp.status == 200
    data = Jason.decode!(resp.resp_body)["data"]
    assert data["pqEnrolled"] == true
    assert data["authMode"] == "hybrid_both"
    assert data["pqKeyId"] == ch["pqKeyId"]

    wall_json = Endpoint.call(conn(:get, "/api/shared/siwa/wall?pq=1"), Endpoint.init([]))
    assert wall_json.status == 200
    wall_data = Jason.decode!(wall_json.resp_body)["data"]
    assert wall_data["stats"]["pqAgents"] >= 1
    assert Enum.any?(wall_data["entries"], &(&1["subject"] == data["subject"]))
  end
end
