defmodule SiwaServer.ArchitectureImprovementsTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SiwaServer.{
    Billing,
    Config,
    ControlPlane,
    Customers,
    RateLimiter,
    Repo,
    TelemetryBuffer,
    VerifyPlane
  }

  alias SiwaServer.Billing.AgentCache
  alias SiwaServer.Customers.{SiteAgent, SiteDailyStat, SiteVerificationEvent}
  alias SiwaServer.Siwa.{ActivityStore, HttpVerifier, Wallet}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    RateLimiter.reset!()
    AgentCache.reset!()

    orig_max_rl = Application.get_env(:siwa_server, :rate_limiter_max_entries)
    orig_tb_mode = Application.get_env(:siwa_server, :telemetry_buffer_mode)

    on_exit(fn ->
      RateLimiter.reset!()
      AgentCache.reset!()
      restore_env(:rate_limiter_max_entries, orig_max_rl)
      restore_env(:telemetry_buffer_mode, orig_tb_mode)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:siwa_server, key)
  defp restore_env(key, val), do: Application.put_env(:siwa_server, key, val)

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

    sign_eip191 = fn text ->
      digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
      {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, priv)
      "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
    end

    %{address: addr, signer: signer, sign_eip191: sign_eip191}
  end

  defp make_production_site(suffix \\ System.unique_integer([:positive])) do
    did = "did:privy:arch-test-#{suffix}"
    {:ok, customer} = ControlPlane.create_customer(did, %{"name" => "Arch Co #{suffix}"})

    customer =
      customer
      |> Ecto.Changeset.change(
        stripe_customer_id: "cus_arch_#{suffix}",
        stripe_subscription_id: "sub_arch_#{suffix}",
        subscription_status: "active"
      )
      |> Repo.update!()

    audience = "arch-site-#{suffix}"
    origin = "https://#{audience}.example"

    {:ok, site} =
      ControlPlane.create_site(did, %{
        "name" => "Arch Site #{suffix}",
        "audience" => audience,
        "environment" => "production",
        "origins" => [origin]
      })

    now = DateTime.utc_now(:second)

    site =
      site
      |> Ecto.Changeset.change(
        origin_proof: :verified,
        verified_origins: [origin],
        origin_proof_verified_at: now
      )
      |> Repo.update!()

    period = Billing.put_period(customer, DateTime.add(now, -60), DateTime.add(now, 3_600), "v2")
    {:ok, {site_key, _cred}} = ControlPlane.create_key(did, site.id)

    %{
      did: did,
      customer: customer,
      site: site,
      period: period,
      site_key: site_key,
      audience: audience,
      origin: origin,
      authority: "#{audience}.example"
    }
  end

  defp sign_request(wallet, audience, authority, path) do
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

    session = %{
      receipt: verified["receipt"],
      key_id: verified["keyId"],
      wallet_address: wallet.address,
      chain_id: 8453
    }

    {:ok, signed} =
      Siwa.RequestAuth.sign_request(
        %{method: "POST", path: path, authority: authority, headers: %{}},
        session,
        wallet.signer
      )

    %{
      "method" => "POST",
      "path" => path,
      "authority" => authority,
      "headers" => signed.headers
    }
  end

  defp count_repo_queries(fun) do
    counter = :counters.new(1, [])
    handler_id = "arch-query-count-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:siwa_server, :repo, :query],
        fn _event, _meas, _meta, c -> :counters.add(c, 1, 1) end,
        counter
      )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  describe "Piece 1 + 3: 3-stage HttpVerifier pipeline & Billing.AgentCache" do
    test "commits replay + billing atomically, warms AgentCache post-commit, and skips billing DB writes on repeat" do
      env = make_production_site()
      wallet = generate_wallet()
      subject = "eip155:8453:#{wallet.address}"

      refute AgentCache.member?(env.period.id, subject)

      # First verification counts the new agent and populates AgentCache ONLY after commit.
      req1 = sign_request(wallet, env.audience, env.authority, "/api/first")

      assert {:ok, %{"code" => "http_envelope_valid", "data" => data1}} =
               HttpVerifier.verify_for_key(req1, env.site_key, env.audience)

      assert data1["usage"] == %{"activeThisPeriod" => true, "newThisPeriod" => true}
      assert AgentCache.member?(env.period.id, subject)

      # Repeat Billing.count_agent/3 hits AgentCache with ZERO Repo queries.
      {{:ok, false}, query_count} =
        count_repo_queries(fn ->
          Billing.count_agent(env.period, env.site, subject)
        end)

      assert query_count == 0

      # Second fresh signed request from the same agent succeeds with newThisPeriod: false.
      req2 = sign_request(wallet, env.audience, env.authority, "/api/second")

      assert {:ok, %{"code" => "http_envelope_valid", "data" => data2}} =
               HttpVerifier.verify_for_key(req2, env.site_key, env.audience)

      assert data2["usage"] == %{"activeThisPeriod" => true, "newThisPeriod" => false}
    end

    test "rolled-back 402 agent_cap_reached never pollutes AgentCache and preserves replay key" do
      env = make_production_site()
      {:ok, {_cust, period}} = Billing.set_cap(env.customer, %{"capCents" => 0})

      Repo.update_all(from(p in Billing.Period, where: p.id == ^period.id),
        set: [active_agents: 500]
      )

      wallet = generate_wallet()
      subject = "eip155:8453:#{wallet.address}"
      req = sign_request(wallet, env.audience, env.authority, "/api/capped")

      assert {:error, {402, "agent_cap_reached", _}} =
               HttpVerifier.verify_for_key(req, env.site_key, env.audience)

      refute AgentCache.member?(period.id, subject)

      # Raising the cap lets the exact same unconsumed signed request succeed!
      {:ok, _} = Billing.set_cap(env.customer, %{"capCents" => 500})

      assert {:ok, %{"code" => "http_envelope_valid", "data" => data}} =
               HttpVerifier.verify_for_key(req, env.site_key, env.audience)

      assert data["usage"] == %{"activeThisPeriod" => true, "newThisPeriod" => true}
      assert AgentCache.member?(period.id, subject)
    end
  end

  describe "Piece 2A: Bounded ETS RateLimiter + Postgres cross-machine split" do
    test "hot verification buckets execute with 0 Postgres queries while outbound/quarantine stay in Postgres" do
      assert RateLimiter.backend_for(:siwa_http_verify) == :ets
      assert RateLimiter.backend_for(:siwa_keyed_site) == :ets
      assert RateLimiter.backend_for(:siwa_site_proof) == :postgres
      assert RateLimiter.backend_for(:siwa_webhook_quarantine) == :postgres
      assert RateLimiter.backend_for(:siwa_billing_invoices) == :postgres

      key = "ets-test-#{System.unique_integer([:positive])}"

      {:ok, queries} =
        count_repo_queries(fn ->
          for _ <- 1..30, do: :ok = RateLimiter.check(:siwa_wall_write, key)
          :ok
        end)

      assert queries == 0
      assert {:error, retry_ms} = RateLimiter.check(:siwa_wall_write, key)
      assert is_integer(retry_ms) and retry_ms > 0

      # Bounded ETS cap sheds unseen keys cleanly rather than growing unbounded.
      Application.put_env(:siwa_server, :rate_limiter_max_entries, 2)
      RateLimiter.reset!()
      assert :ok = RateLimiter.check(:siwa_wall_write, "cap-k1")
      assert :ok = RateLimiter.check(:siwa_wall_write, "cap-k2")
      assert {:error, _retry} = RateLimiter.check(:siwa_wall_write, "cap-k3")
      assert RateLimiter.size() == 2
    end
  end

  describe "Piece 2B: Coalescing TelemetryBuffer GenServer" do
    test "coalesces repeated site and activity writes in memory and flushes accurately in bulk" do
      env = make_production_site()
      wallet = generate_wallet()
      subject = "eip155:8453:#{wallet.address}"

      Application.put_env(:siwa_server, :telemetry_buffer_mode, :buffered)

      for i <- 1..4 do
        TelemetryBuffer.record_site_event(%{
          site_id: env.site.id,
          outcome: :verified,
          http_status: 200,
          method: "GET",
          path: "/items/#{i}",
          authority: env.authority,
          subject: subject,
          effective_policy: "ecc_only",
          latency_ms: 4
        })

        TelemetryBuffer.record_site_agent_verified(env.site.id, %{
          subject: subject,
          effective_policy: "ecc_only"
        })

        TelemetryBuffer.record_site_daily_verified(env.site.id, subject)
        TelemetryBuffer.record_activity(wallet.address, env.audience, i == 1)
      end

      TelemetryBuffer.record_site_agent_refused(env.site.id, subject)
      TelemetryBuffer.record_site_daily_refused(env.site.id, "agent_blocked")

      # Before flush, buffer holds the queued deltas without blocking callers.
      before_stats = TelemetryBuffer.stats()
      assert before_stats.buffered > 0

      :ok = TelemetryBuffer.flush()
      after_stats = TelemetryBuffer.stats()
      assert after_stats.buffered == 0
      assert after_stats.flushed_batches >= 1

      events = SiteVerificationEvent.recent_for_site(env.site.id, 10)
      assert length(events) == 4

      [agent_row] = SiteAgent.list_for_site(env.site.id, 10)
      assert agent_row.subject == subject
      assert agent_row.verified_requests == 4
      assert agent_row.refused_requests == 1

      series = SiteDailyStat.series_for_site(env.site.id, 7)
      assert series["totals"]["verifiedRequests"] == 4
      assert series["totals"]["refusedRequests"] == 1
      assert series["totals"]["blockedRefusals"] == 1
      assert series["totals"]["distinctAgents"] == 1

      # Verify ActivityStore bulk upsert landed both siwa_agent_daily_activity & siwa_seen_wallets.
      orig_siwa = Application.fetch_env!(:siwa_server, :siwa)

      Application.put_env(
        :siwa_server,
        :siwa,
        Keyword.put(orig_siwa, :wallet_origins, %{env.audience => [env.origin]})
      )

      try do
        [day_row] = ActivityStore.days(wallet.address, DateTime.add(DateTime.utc_now(), -3_600))
        assert day_row.accepted == 4
        assert day_row.leases == 1
      after
        Application.put_env(:siwa_server, :siwa, orig_siwa)
      end
    end
  end

  describe "Piece 4: VerifyPlane vs ControlPlane separation & runtime plane config" do
    test "VerifyPlane resolves keys/denylists cleanly and Customers delegates both planes" do
      env = make_production_site()
      subject = "eip155:8453:0xabcdefabcdefabcdefabcdefabcdefabcdefabcd"

      assert {:ok, %{site: found_site, customer: found_customer}} =
               VerifyPlane.site_for_key(env.site_key)

      assert found_site.id == env.site.id
      assert found_customer.id == env.customer.id
      assert VerifyPlane.site_audience?(env.audience)
      refute VerifyPlane.blocked_agent?(env.site.id, subject, nil)

      {:ok, _blocked} =
        ControlPlane.block_agent(env.did, env.site.id, %{
          "kind" => "subject",
          "value" => subject,
          "reason" => "abuse"
        })

      assert VerifyPlane.blocked_agent?(env.site.id, subject, nil)
      assert Customers.blocked_agent?(env.site.id, subject, nil)

      # Runtime plane parsing supports independent verify/control scaling.
      assert Config.runtime_plane!(nil) == :all
      assert Config.runtime_plane!("all") == :all
      assert Config.runtime_plane!("verify") == :verify
      assert Config.runtime_plane!("control") == :control
      assert_raise ArgumentError, fn -> Config.runtime_plane!("bogus") end
    end
  end
end
