defmodule SiwaServerWeb.SiteAuthTarpitTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias SiwaServer.{RateLimiter, Repo}
  alias SiwaServerWeb.{Endpoint, Metrics}
  alias SiwaServerWeb.Plugs.ScannerTarpit

  @activity_key "siwa-test-regents-activity-read-key-0001"
  @hosted_key "siwa-test-regents-hosted-signing-key-0001"
  @wallet "0x1111111111111111111111111111111111111111"
  @since "2026-12-01T00:00:00Z"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)
    orig_tarpit = Application.get_env(:siwa_server, :scanner_tarpit_enabled)

    updated_siwa =
      orig_siwa
      |> Keyword.put(:activity_readers, %{"regents" => @activity_key})
      |> Keyword.put(:hosted_signers, %{"regents" => @hosted_key})

    Application.put_env(:siwa_server, :siwa, updated_siwa)
    Application.put_env(:siwa_server, :scanner_tarpit_enabled, true)

    ScannerTarpit.reset!()
    RateLimiter.reset!()

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)
      Application.put_env(:siwa_server, :scanner_tarpit_enabled, orig_tarpit)
      ScannerTarpit.reset!()
      RateLimiter.reset!()
    end)

    :ok
  end

  defp post_json(path, body, opts) do
    ip = Keyword.get(opts, :remote_ip, {198, 51, 100, 1})
    auth_headers = Keyword.get(opts, :authorization_headers, [])

    conn =
      conn(:post, path, Jason.encode!(body))
      |> Map.put(:remote_ip, ip)
      |> put_req_header("content-type", "application/json")

    conn =
      Enum.reduce(auth_headers, conn, fn value, acc ->
        %{acc | req_headers: acc.req_headers ++ [{"authorization", value}]}
      end)

    Endpoint.call(conn, Endpoint.init([]))
  end

  defp attach_telemetry(events) do
    parent = self()
    id = "site-auth-tarpit-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        id,
        events,
        fn event, measurements, metadata, _config ->
          send(parent, {:telemetry_event, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
    :ok
  end

  defp valid_activity_body, do: %{"wallet_address" => @wallet, "since" => @since}

  defp valid_hosted_register_body do
    %{"operation" => "register", "identity_key" => String.duplicate("a", 64)}
  end

  describe "ActivityController auth split" do
    test "absent or blank authorization header returns 401, emits missing_key, logs warning, and marks tarpit" do
      attach_telemetry([[:siwa_server, :siwa, :activity, :read]])

      for {headers, octet} <- [
            {[], 10},
            {[""], 11},
            {["   \t  "], 12},
            {["Bearer"], 13},
            {["Bearer   "], 14},
            {["bearer "], 15}
          ] do
        ScannerTarpit.reset!()

        {conn, log} =
          with_log(fn ->
            post_json("/api/shared/siwa/activity", valid_activity_body(),
              remote_ip: {198, 51, 100, octet},
              authorization_headers: headers
            )
          end)

        assert conn.status == 401
        assert Jason.decode!(conn.resp_body)["error"]["code"] == "activity_read_unauthorized"
        assert conn.private[:scanner_tarpit_missing_key] == true
        assert ScannerTarpit.size() == 1
        assert log =~ "activity read refused: missing authorization header"

        assert_received {:telemetry_event, [:siwa_server, :siwa, :activity, :read], %{},
                         %{reader: "missing_key"}}
      end
    end

    test "mismatched non-empty authorization header returns 401, emits invalid_key, never logs secret, and skips tarpit" do
      attach_telemetry([[:siwa_server, :siwa, :activity, :read]])
      secret_probe = "super-secret-wrong-activity-token-999999"

      for {headers, octet} <- [
            {["Bearer " <> secret_probe], 20},
            {[secret_probe], 21},
            {["Bearer " <> @activity_key, "Bearer " <> secret_probe], 22}
          ] do
        ScannerTarpit.reset!()

        {conn, log} =
          with_log(fn ->
            post_json("/api/shared/siwa/activity", valid_activity_body(),
              remote_ip: {198, 51, 100, octet},
              authorization_headers: headers
            )
          end)

        assert conn.status == 401
        assert Jason.decode!(conn.resp_body)["error"]["code"] == "activity_read_unauthorized"
        refute Map.get(conn.private, :scanner_tarpit_missing_key, false)
        assert ScannerTarpit.size() == 0
        assert log =~ "activity read refused: invalid site key presented"
        refute log =~ secret_probe

        assert_received {:telemetry_event, [:siwa_server, :siwa, :activity, :read], %{},
                         %{reader: "invalid_key"}}
      end
    end

    test "valid site key returns 200, emits site reader label, and never records tarpit strike" do
      attach_telemetry([[:siwa_server, :siwa, :activity, :read]])

      conn =
        post_json("/api/shared/siwa/activity", valid_activity_body(),
          remote_ip: {198, 51, 100, 30},
          authorization_headers: ["Bearer " <> @activity_key]
        )

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert is_list(body["data"]["days"])
      assert ScannerTarpit.size() == 0

      assert_received {:telemetry_event, [:siwa_server, :siwa, :activity, :read], %{},
                       %{reader: "regents"}}
    end
  end

  describe "HostedController auth split" do
    test "absent or blank authorization header returns 401, emits missing_key, logs warning, and marks tarpit" do
      attach_telemetry([[:siwa_server, :siwa, :hosted, :request]])

      for {headers, octet} <- [
            {[], 40},
            {[""], 41},
            {["   "], 42},
            {["Bearer"], 43},
            {["Bearer   "], 44}
          ] do
        ScannerTarpit.reset!()

        {conn, log} =
          with_log(fn ->
            post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
              remote_ip: {198, 51, 100, octet},
              authorization_headers: headers
            )
          end)

        assert conn.status == 401
        assert Jason.decode!(conn.resp_body)["error"]["code"] == "hosted_unauthorized"
        assert conn.private[:scanner_tarpit_missing_key] == true
        assert ScannerTarpit.size() == 1
        assert log =~ "hosted request refused: missing authorization header"

        assert_received {:telemetry_event, [:siwa_server, :siwa, :hosted, :request], %{},
                         %{site: "missing_key"}}
      end
    end

    test "mismatched non-empty authorization header returns 401, emits invalid_key, never logs secret, and skips tarpit" do
      attach_telemetry([[:siwa_server, :siwa, :hosted, :request]])
      secret_probe = "super-secret-wrong-hosted-token-888888"

      for {headers, octet} <- [
            {["Bearer " <> secret_probe], 50},
            {[secret_probe], 51},
            {["Bearer " <> @hosted_key, "Bearer " <> secret_probe], 52}
          ] do
        ScannerTarpit.reset!()

        {conn, log} =
          with_log(fn ->
            post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
              remote_ip: {198, 51, 100, octet},
              authorization_headers: headers
            )
          end)

        assert conn.status == 401
        assert Jason.decode!(conn.resp_body)["error"]["code"] == "hosted_unauthorized"
        refute Map.get(conn.private, :scanner_tarpit_missing_key, false)
        assert ScannerTarpit.size() == 0
        assert log =~ "hosted request refused: invalid hosted signing key presented"
        refute log =~ secret_probe

        assert_received {:telemetry_event, [:siwa_server, :siwa, :hosted, :request], %{},
                         %{site: "invalid_key"}}
      end
    end

    test "valid site key returns 200, emits site label, and never records tarpit strike" do
      attach_telemetry([[:siwa_server, :siwa, :hosted, :request]])

      conn =
        post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
          remote_ip: {198, 51, 100, 60},
          authorization_headers: ["Bearer " <> @hosted_key]
        )

      assert conn.status == 200
      assert %{"address" => "0x" <> _hex} = Jason.decode!(conn.resp_body)
      assert ScannerTarpit.size() == 0

      assert_received {:telemetry_event, [:siwa_server, :siwa, :hosted, :request], %{},
                       %{site: "regents"}}
    end
  end

  describe "ScannerTarpit missing_key shedding vs keyed exemption" do
    test "sheds unauthenticated missing_key burst on /activity with 429 while leaving other IPs unaffected" do
      attach_telemetry([[:siwa_server, :scanner_tarpit, :blocked]])
      attacker_ip = {203, 0, 113, 10}
      site_ip = {203, 0, 113, 11}

      capture_log(fn ->
        for _ <- 1..90 do
          resp = post_json("/api/shared/siwa/activity", %{}, remote_ip: attacker_ip)
          assert resp.status == 401
        end
      end)

      shed = post_json("/api/shared/siwa/activity", %{}, remote_ip: attacker_ip)
      assert shed.status == 429
      assert Jason.decode!(shed.resp_body)["error"]["code"] == "rate_limited"
      assert [retry_after] = get_resp_header(shed, "retry-after")
      assert String.to_integer(retry_after) > 0

      assert_received {:telemetry_event, [:siwa_server, :scanner_tarpit, :blocked], %{count: 1},
                       %{reason: :tarpit_active}}

      # Legitimate site on its own IP remains completely unaffected.
      ok_resp =
        post_json("/api/shared/siwa/activity", valid_activity_body(),
          remote_ip: site_ip,
          authorization_headers: ["Bearer " <> @activity_key]
        )

      assert ok_resp.status == 200
    end

    test "sheds unauthenticated missing_key burst on /hosted with 429" do
      attach_telemetry([[:siwa_server, :scanner_tarpit, :blocked]])
      attacker_ip = {203, 0, 113, 20}

      capture_log(fn ->
        for _ <- 1..90 do
          resp = post_json("/api/shared/siwa/hosted", %{}, remote_ip: attacker_ip)
          assert resp.status == 401
        end
      end)

      shed = post_json("/api/shared/siwa/hosted", %{}, remote_ip: attacker_ip)
      assert shed.status == 429
      assert Jason.decode!(shed.resp_body)["error"]["code"] == "rate_limited"
      assert [retry_after] = get_resp_header(shed, "retry-after")
      assert String.to_integer(retry_after) > 0

      assert_received {:telemetry_event, [:siwa_server, :scanner_tarpit, :blocked], %{count: 1},
                       %{reason: :tarpit_active}}
    end

    test "never tarpit-bans invalid_key or valid-key error bursts on /activity or /hosted" do
      activity_ip = {203, 0, 113, 30}
      hosted_ip = {203, 0, 113, 31}
      bad_params_ip = {203, 0, 113, 32}

      capture_log(fn ->
        for _ <- 1..95 do
          r1 =
            post_json("/api/shared/siwa/activity", valid_activity_body(),
              remote_ip: activity_ip,
              authorization_headers: ["Bearer mismatched-site-key-1234567890"]
            )

          assert r1.status == 401

          r2 =
            post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
              remote_ip: hosted_ip,
              authorization_headers: ["Bearer mismatched-hosted-key-1234567890"]
            )

          assert r2.status == 401

          r3 =
            post_json("/api/shared/siwa/activity", %{"wallet_address" => "not-an-address"},
              remote_ip: bad_params_ip,
              authorization_headers: ["Bearer " <> @activity_key]
            )

          assert r3.status == 400
        end
      end)

      assert ScannerTarpit.size() == 0
    end
  end

  describe "Metrics Prometheus exposition" do
    test "exposes missing_key, invalid_key, and site labels cleanly with no legacy refused label" do
      capture_log(fn ->
        assert post_json("/api/shared/siwa/activity", valid_activity_body(),
                 remote_ip: {203, 0, 113, 40}
               ).status == 401

        assert post_json("/api/shared/siwa/activity", valid_activity_body(),
                 remote_ip: {203, 0, 113, 41},
                 authorization_headers: ["Bearer wrong-key-for-metrics"]
               ).status == 401

        assert post_json("/api/shared/siwa/activity", valid_activity_body(),
                 remote_ip: {203, 0, 113, 42},
                 authorization_headers: ["Bearer " <> @activity_key]
               ).status == 200

        assert post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
                 remote_ip: {203, 0, 113, 43}
               ).status == 401

        assert post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
                 remote_ip: {203, 0, 113, 44},
                 authorization_headers: ["Bearer wrong-hosted-key-for-metrics"]
               ).status == 401

        assert post_json("/api/shared/siwa/hosted", valid_hosted_register_body(),
                 remote_ip: {203, 0, 113, 45},
                 authorization_headers: ["Bearer " <> @hosted_key]
               ).status == 200
      end)

      metrics_conn = Metrics.call(conn(:get, "/metrics"), Metrics.init([]))
      assert metrics_conn.status == 200
      body = metrics_conn.resp_body

      assert body =~ ~r/^siwa_server_siwa_activity_reads_total\{reader="missing_key"\} [1-9]\d*$/m
      assert body =~ ~r/^siwa_server_siwa_activity_reads_total\{reader="invalid_key"\} [1-9]\d*$/m
      assert body =~ ~r/^siwa_server_siwa_activity_reads_total\{reader="regents"\} [1-9]\d*$/m

      assert body =~ ~r/^siwa_server_siwa_hosted_requests_total\{site="missing_key"\} [1-9]\d*$/m
      assert body =~ ~r/^siwa_server_siwa_hosted_requests_total\{site="invalid_key"\} [1-9]\d*$/m
      assert body =~ ~r/^siwa_server_siwa_hosted_requests_total\{site="regents"\} [1-9]\d*$/m

      refute body =~ ~s(siwa_server_siwa_activity_reads_total{reader="refused"})
      refute body =~ ~s(siwa_server_siwa_hosted_requests_total{site="refused"})
    end
  end
end
