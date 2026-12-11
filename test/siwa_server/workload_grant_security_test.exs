defmodule SiwaServer.WorkloadGrantSecurityTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias SiwaServer.{Config, Repo}
  alias SiwaServer.Siwa.Wallet

  @endpoint SiwaServerWeb.Endpoint
  @grant_path "/api/shared/siwa/workload-grant"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)

    keys =
      Enum.map_join(1..2, ",", fn _key ->
        {_public, private} = :crypto.generate_key(:ecdh, :secp256r1)

        private
        |> :binary.decode_unsigned()
        |> then(&<<&1::256>>)
        |> Base.url_encode64(padding: false)
      end)

    Application.put_env(
      :siwa_server,
      :siwa,
      orig_siwa
      |> Keyword.put(:wallet_origins, %{"regents" => ["https://regents.sh"]})
      |> Keyword.put(
        :card_keys,
        Config.card_keys!(Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false))
      )
      |> Keyword.put(:grant_keys, Config.grant_keys!(keys))
    )

    on_exit(fn -> Application.put_env(:siwa_server, :siwa, orig_siwa) end)

    :ok
  end

  test "a signed request gets a grant a receiver can check against the published keys and metadata" do
    agent = sign_in()

    body = %{
      "audience" => "https://auth.example.com",
      "audTenant" => "acme-prod",
      "scope" => "tickets:read tickets:write"
    }

    conn = grant(agent, body)
    assert %{"code" => "workload_grant", "data" => answer} = json_response(conn, 200)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert Map.keys(answer) == ~w(audience expiresAt grant issuer subject)

    {header, claims} = check(answer["grant"])

    assert header["alg"] == "ES256"
    assert header["typ"] == "oauth-wag+jwt"
    refute Map.has_key?(header, "crit")

    assert claims["sub"] == agent.subject

    assert claims["iss"] ==
             SiwaServerWeb.Endpoint.url() <> "/issuers/eip155/8453/#{agent.address}"

    assert claims["aud"] == "https://auth.example.com"
    assert claims["aud_tenant"] == "acme-prod"
    assert claims["scope"] == "tickets:read tickets:write"
    assert claims["exp"] - claims["iat"] == 60
    assert claims["nbf"] == claims["iat"] - 15
    assert claims["exp"] > System.os_time(:second)
    assert byte_size(claims["jti"]) in 1..256

    assert answer["issuer"] == claims["iss"]
    assert answer["subject"] == claims["sub"]
    assert answer["audience"] == claims["aud"]
    assert answer["expiresAt"] == claims["exp"] |> DateTime.from_unix!() |> DateTime.to_iso8601()

    metadata_conn =
      get(build_conn(), URI.parse(claims["iss"]).path <> "/.well-known/openid-configuration")

    assert json_response(metadata_conn, 200) == %{
             "issuer" => claims["iss"],
             "jwks_uri" => SiwaServerWeb.Endpoint.url() <> "/.well-known/workload-jwks.json"
           }

    second = grant(agent, %{"audience" => "https://auth.example.com"})
    {_header, second_claims} = check(json_response(second, 200)["data"]["grant"])
    assert second_claims["jti"] != claims["jti"]
    refute Map.has_key?(second_claims, "aud_tenant")
    refute Map.has_key?(second_claims, "scope")
  end

  test "the issuer and subject come only from the signer, and a signed request gives one grant" do
    agent = sign_in()
    other = sign_in()

    for extra <- [%{"subject" => other.subject}, %{"issuer" => "https://evil.example"}] do
      body = Map.merge(%{"audience" => "https://auth.example.com"}, extra)
      assert %{"error" => %{"code" => "invalid_request"}} = json_response(grant(agent, body), 400)
    end

    request = signed(agent, %{"audience" => "https://auth.example.com"})
    {_header, claims} = check(json_response(send_grant(request), 200)["data"]["grant"])
    assert claims["sub"] == agent.subject
    refute claims["sub"] == other.subject

    assert %{"error" => %{"code" => "request_replayed"}} =
             json_response(send_grant(request), 409)
  end

  test "with no grant keys the endpoint is off and the hello card keys are unchanged" do
    hello_card_keys = get(build_conn(), "/.well-known/jwks.json").resp_body
    agent = sign_in()

    Application.put_env(
      :siwa_server,
      :siwa,
      Keyword.put(Application.fetch_env!(:siwa_server, :siwa), :grant_keys, [])
    )

    assert %{"error" => %{"code" => "workload_grant_not_configured"}} =
             json_response(grant(agent, %{"audience" => "https://auth.example.com"}), 503)

    assert json_response(get(build_conn(), "/.well-known/workload-jwks.json"), 200) == %{
             "keys" => []
           }

    assert get(build_conn(), "/.well-known/jwks.json").resp_body == hello_card_keys
    assert hello_card_keys == Jason.encode!(SiwaServer.HelloCard.jwks())
  end

  test "refuses an audience that is not an https issuer, and an unsigned request" do
    agent = sign_in()

    for audience <- [
          "http://auth.example.com",
          "https://auth.example.com#fragment",
          "https://auth.example.com/" <> String.duplicate("a", 255 - 25 + 1)
        ] do
      assert %{"error" => %{"code" => "invalid_request"}} =
               json_response(grant(agent, %{"audience" => audience}), 400)
    end

    assert %{"error" => %{"code" => "http_headers_missing"}} =
             json_response(
               send_grant(%{headers: %{}, body: ~s({"audience":"https://auth.example.com"})}),
               401
             )
  end

  test "issuer metadata answers only for a well-formed agent address" do
    address = "0x" <> String.duplicate("ab", 20)

    for path <- [
          "/issuers/eip155/0/#{address}",
          "/issuers/eip155/08453/#{address}",
          "/issuers/eip155/8453/0x" <> String.duplicate("AB", 20),
          "/issuers/eip155/8453/0xabc"
        ] do
      conn = get(build_conn(), path <> "/.well-known/openid-configuration")
      assert %{"error" => %{"code" => "workload_issuer_not_found"}} = json_response(conn, 404)
      refute conn.resp_body =~ path |> String.split("/") |> List.last()
    end
  end

  # The grant's signature checked as a receiver checks it: with the published
  # key its `kid` names, read from the published key set.
  defp check(grant) do
    [encoded_header, encoded_claims, _signature] = String.split(grant, ".")
    header = encoded_header |> Base.url_decode64!(padding: false) |> Jason.decode!()

    keys = json_response(get(build_conn(), "/.well-known/workload-jwks.json"), 200)["keys"]

    assert [%{"kty" => "EC", "crv" => "P-256", "alg" => "ES256", "use" => "sig"} = key] =
             Enum.filter(keys, &(&1["kid"] == header["kid"]))

    assert {true, _payload, _jws} =
             JOSE.JWS.verify_strict(JOSE.JWK.from_map(key), ["ES256"], grant)

    {header, encoded_claims |> Base.url_decode64!(padding: false) |> Jason.decode!()}
  end

  defp grant(agent, body), do: agent |> signed(body) |> send_grant()

  defp send_grant(%{headers: headers, body: body}) do
    url = URI.parse(SiwaServerWeb.Endpoint.url())

    headers
    |> Enum.reduce(%{build_conn() | host: url.host, port: url.port}, fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> put_req_header("content-type", "application/json")
    |> post(@grant_path, body)
  end

  defp signed(agent, body) do
    body = Jason.encode!(body)

    {:ok, request} =
      Siwa.RequestAuth.sign_request(
        %{
          method: "POST",
          path: @grant_path,
          authority: Siwa.Contract.authority(SiwaServerWeb.Endpoint.url()),
          headers: %{},
          body: body
        },
        agent.session,
        agent.signer
      )

    %{headers: request.headers, body: body}
  end

  defp sign_in do
    private = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(private)
    <<_::binary-size(12), address::binary-size(20)>> = ExKeccak.hash_256(xy)
    address = "0x" <> Base.encode16(address, case: :lower)

    signer =
      Siwa.LocalSigner.from_private_key(
        "0x" <> Base.encode16(private, case: :lower),
        "0x04" <> Base.encode16(xy, case: :lower),
        address: address
      )

    challenge = %{"wallet_address" => address, "chain_id" => 8453, "audience" => "regents"}
    {:ok, %{"data" => nonce}} = Wallet.issue_nonce(challenge)

    {:ok, %{"data" => verified}} =
      challenge
      |> Map.merge(%{"nonce" => nonce["nonce"], "message" => nonce["message"]})
      |> Map.put("signature", sign_eip191(private, nonce["message"]))
      |> Wallet.verify()

    %{
      address: address,
      subject: "eip155:8453:#{address}",
      signer: signer,
      session: %{
        receipt: verified["receipt"],
        key_id: verified["keyId"],
        wallet_address: address,
        chain_id: 8453
      }
    }
  end

  defp sign_eip191(private, text) do
    digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
    {:ok, {signature, v}} = ExSecp256k1.sign_compact(digest, private)
    "0x" <> Base.encode16(signature <> <<v + 27>>, case: :lower)
  end
end
