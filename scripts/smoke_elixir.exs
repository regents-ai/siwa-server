# Behavioral smoke suite for siwa-server against an ephemeral PostgreSQL DB.
# Executed via `./scripts/smoke.sh` (`make smoke`).
alias SiwaServer.{AgentRegistration, Billing, Config, DailyStats, PostQuantum.Credentials, Repo}
alias SiwaServer.AgentRegistration.Multicall
alias SiwaServer.Billing.{Notice, Period, Subscription}
alias SiwaServer.Customers.Customer
alias SiwaServer.Siwa.{ActivityStore, CleanupWorker, HttpVerifier, Wallet}
alias SiwaServerWeb.Plugs.ScannerTarpit

assert = fn cond?, msg ->
  unless cond?, do: raise("ASSERTION FAILED: #{msg}")
end

IO.puts("  -> 1. Permanent daily stats & seen wallets survive 30-day pruning (S3)")
today = Date.utc_today()
old_day = Date.add(today, -45)
recent_day = Date.add(today, -5)
w1 = "0x1111111111111111111111111111111111111111"
w2 = "0x2222222222222222222222222222222222222222"
w3 = "0x3333333333333333333333333333333333333333"
now_dt = DateTime.utc_now()

Repo.query!(
  """
  INSERT INTO siwa_agent_daily_activity
    (wallet_address, audience, day, accepted, leases, first_seen_at, last_seen_at)
  VALUES
    ($1, 'regents', $3, 17, 1, $5, $5),
    ($2, 'regents', $3, 5, 0, $5, $5),
    ($2, 'regents', $4, 11, 0, $5, $5)
  """,
  [w1, w2, old_day, recent_day, now_dt]
)

assert.(:ok == ActivityStore.record(w3, "regents", true), "ActivityStore.record failed")
assert.(:ok == ActivityStore.record(w3, "regents", false), "ActivityStore.record 2 failed")

{:ok, deleted} = ActivityStore.cleanup_expired(now_dt, 500)
assert.(deleted == 2, "Expected 2 expired activity rows deleted, got #{deleted}")

DailyStats.reset!()
{:ok, snap, :fresh} = DailyStats.snapshot()
idx_old = Enum.find_index(snap["days"], &(&1 == Date.to_iso8601(old_day)))
idx_recent = Enum.find_index(snap["days"], &(&1 == Date.to_iso8601(recent_day)))
idx_today = Enum.find_index(snap["days"], &(&1 == Date.to_iso8601(today)))
[req_series, wal_series] = snap["series"]

assert.(Enum.at(req_series["values"], idx_old) == 22, "45-day-old requests should be 22")
assert.(Enum.at(wal_series["values"], idx_old) == 2, "45-day-old active wallets should be 2")
assert.(Enum.at(req_series["values"], idx_recent) == 11, "5-day-old requests should be 11")
assert.(Enum.at(req_series["values"], idx_today) == 2, "today requests should be 2")
assert.(req_series["total_all_time"] == 35, "total_all_time requests should be 35")
assert.(wal_series["total_all_time"] == 3, "total_all_time wallets should be 3")

conn_stats =
  Plug.Test.conn(:get, "/stats/daily")
  |> Plug.Conn.put_req_header("accept", "text/html,application/xhtml+xml,*/*")
  |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))

assert.(conn_stats.status == 200, "GET /stats/daily with browser Accept should be 200")

IO.puts("  -> 2. AgentRegistration EIP-55/zero validation & Multicall3 encode/decode/evaluate")
bad_checksum = "0x5aaeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
zero_addr = "0x0000000000000000000000000000000000000000"
good_addr = "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"

{:error, {400, "invalid_request", _}} =
  AgentRegistration.step(%{"wallet_address" => bad_checksum, "name" => "T", "description" => "D"})

{:error, {400, "invalid_request", _}} =
  AgentRegistration.step(%{"wallet_address" => zero_addr, "name" => "T", "description" => "D"})

{:ok, %{"code" => "registration_step"}} =
  AgentRegistration.step(%{"wallet_address" => good_addr, "name" => "T", "description" => "D"})

# Multicall3 round-trip encode & decode + owner pair evaluation
mc_calldata =
  Multicall.encode([
    {"0x8004a169fb4a3325136eb29fa0ceb6d2e539a432", true, "0x6352211e" <> String.duplicate("0", 64)}
  ])

assert.(String.starts_with?(mc_calldata, "0x82ad56cb"), "Multicall3 selector must be 0x82ad56cb")

addr_word = <<0::96, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8,
  0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8, 0x11::8,
  0x11::8, 0x11::8>>

other_word = <<0::96, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8,
  0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8, 0x22::8,
  0x22::8, 0x22::8>>

encoded_ret =
  ABI.TypeEncoder.encode(
    [[{true, addr_word}, {false, <<>>}]],
    [{:array, {:tuple, [:bool, :bytes]}}]
  )

{:ok, [{true, ^addr_word}, {false, <<>>}]} = Multicall.decode(encoded_ret, 2)
assert.(:error == Multicall.decode(encoded_ret, 3), "Multicall count mismatch must fail")
assert.({:ok, true} == AgentRegistration.evaluate_owner_pair(w1, {true, addr_word}, {false, <<>>}), "ownerOf match")
assert.({:ok, true} == AgentRegistration.evaluate_owner_pair(w1, {true, other_word}, {true, addr_word}), "getAgentWallet match")
assert.({:ok, false} == AgentRegistration.evaluate_owner_pair(w1, {false, <<>>}, {false, <<>>}), "both reverted -> ended")
assert.({:error, _} = AgentRegistration.evaluate_owner_pair(w1, {true, <<1, 2, 3>>}, {false, <<>>}), "malformed -> error")

IO.puts("  -> 3. Trailing-slash RawBody & chunked capture (M6)")
conn_hc =
  Plug.Test.conn(:post, "/api/shared/siwa/hello-card/", "{}")
  |> Plug.Conn.put_req_header("content-type", "application/json")
  |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))

assert.(conn_hc.status in [400, 401, 503], "Trailing-slash hello-card should not crash")
assert.(conn_hc.private[:raw_body] == "{}", "RawBody should capture body with trailing slash")

chunk_conn = Plug.Test.conn(:post, "/api/shared/siwa/hello-card/", "hello world")
{:more, "hello", chunk_conn} = SiwaServerWeb.RawBody.read_body(chunk_conn, length: 5)
{:ok, " world", chunk_conn} = SiwaServerWeb.RawBody.read_body(chunk_conn, length: 20)
assert.(chunk_conn.private[:raw_body] == "hello world", "Chunked RawBody must accumulate")

IO.puts("  -> 4. Fail-closed DB faults, unknown audience & keyless kill-switch (M4, 3A)")
{:error, {403, "wallet_audience_disabled", _}} = HttpVerifier.verify(%{}, "not-a-known-site")

orig_siwa = Application.fetch_env!(:siwa_server, :siwa)
Application.put_env(:siwa_server, :siwa, Keyword.put(orig_siwa, :allow_keyless_verify, false))
{:error, {401, "site_key_required", _}} = HttpVerifier.verify(%{}, "regents")
Application.put_env(:siwa_server, :siwa, orig_siwa)

Repo.query!("ALTER TABLE siwa_nonces RENAME TO siwa_nonces_hidden")
{:error, {503, _, _}} = Wallet.issue_nonce(%{"wallet_address" => good_addr, "chain_id" => 8453, "audience" => "regents"})
Repo.query!("ALTER TABLE siwa_nonces_hidden RENAME TO siwa_nonces")

Repo.query!("ALTER TABLE siwa_hosted_identities RENAME TO siwa_hosted_identities_hidden")
assert.(
  {:error, :service_unavailable} ==
    SiwaServer.HostedRequests.handle("regents", %{
      "operation" => "register",
      "identity_key" => String.duplicate("a", 64)
    }),
  "HostedRequests must return {:error, :service_unavailable} on DB outage"
)
Repo.query!("ALTER TABLE siwa_hosted_identities_hidden RENAME TO siwa_hosted_identities")

Repo.query!("ALTER TABLE agent_book_acceptances RENAME TO agent_book_acceptances_hidden")
{:error, {503, "service_unavailable", _}} =
  SiwaServer.AgentBook.challenge(%{"wallet_address" => good_addr, "chain_id" => 8453})
Repo.query!("ALTER TABLE agent_book_acceptances_hidden RENAME TO agent_book_acceptances")

IO.puts("  -> 5. Billing multi-month catch-up, multi-price Stripe matching & quarantine filters")
paid_cust =
  Repo.insert!(%Customer{
    owner_did: "did:privy:smoke_catchup",
    name: "Catchup Corp",
    kind: :paid,
    subscription_status: "active",
    stripe_customer_id: "cus_smoke_catchup"
  })

old_start = DateTime.add(DateTime.utc_now(), -150 * 86_400, :second)
old_end = DateTime.shift(old_start, month: 1)

Repo.insert!(%Period{
  customer_id: paid_cust.id,
  starts_at: old_start,
  ends_at: old_end,
  cap_cents: nil,
  max_agents: nil
})

{:ok, caught_up} = Billing.period_to_count(paid_cust)
now_s = DateTime.utc_now()
assert.(DateTime.compare(caught_up.starts_at, now_s) != :gt, "Caught-up period must start <= now")
assert.(DateTime.compare(caught_up.ends_at, now_s) == :gt, "Caught-up period must end > now")

# Multi-price matching (Config.stripe_accepted_price_ids! + Subscription.select_period_bounds/2)
assert.(
  ["price_live", "price_test"] == Config.stripe_accepted_price_ids!("price_live", "price_test,price_live"),
  "Accepted price IDs must keep primary first and dedupe"
)

sub_payload = %{
  "items" => %{
    "data" => [
      %{
        "price" => %{"id" => "price_test"},
        "current_period_start" => 1_700_000_000,
        "current_period_end" => 1_702_592_000
      }
    ]
  }
}

assert.(
  {:ok, 1_700_000_000, 1_702_592_000, :matched} ==
    Subscription.select_period_bounds(sub_payload, ["price_live", "price_test"]),
  "Accepted legacy price ID must match without fallback warning"
)

assert.(
  {:ok, 1_700_000_000, 1_702_592_000, :fallback} ==
    Subscription.select_period_bounds(sub_payload, ["price_other"]),
  "Unrecognized single price ID must fall back cleanly instead of crashing"
)

unix_now = System.system_time(:second)
hex64 = String.duplicate("a", 64)
assert.(Notice.well_formed_signature?("t=#{unix_now},v1=#{hex64}", unix_now), "fresh sig ok")
assert.(not Notice.well_formed_signature?("t=#{unix_now - 400},v1=#{hex64}", unix_now), "stale sig rejected")
assert.(not Notice.actionable_payload?("not json"), "non-json rejected")
assert.(Notice.actionable_payload?(~s({"id":"evt_2","type":"customer.subscription.updated","data":{"object":{"object":"subscription","id":"sub_1"}}})), "sub event actionable")

IO.puts("  -> 6. PostQuantum ML-DSA-65 atomic enrollment (OTP 29)")
assert.(Credentials.runtime_supported?(), "OTP 29 ML-DSA-65 must be supported")
{pq_pub, pq_priv} = :crypto.generate_key(:mldsa65, [])
eth_priv = :crypto.strong_rand_bytes(32)
{:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(eth_priv)
<<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
eth_addr = "0x" <> Base.encode16(addr_bytes, case: :lower)

{:ok, %{"data" => ch}} =
  Credentials.issue_enrollment_challenge(%{
    "wallet_address" => eth_addr,
    "chain_id" => 8453,
    "algorithm" => "mldsa65",
    "public_key" => Base.encode64(pq_pub)
  })

msg = ch["message"]
pq_sig = :crypto.sign(:mldsa65, :none, ch["pqSigningPrefix"] <> msg, pq_priv)
digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(msg)}" <> msg)
{:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, eth_priv)
ecc_sig = "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)

{:ok, %{"code" => "pq_credential_enrolled"}} =
  Credentials.enroll(%{
    "wallet_address" => eth_addr,
    "chain_id" => 8453,
    "pq_key_id" => ch["pqKeyId"],
    "nonce" => ch["nonce"],
    "message" => msg,
    "ecc_signature" => ecc_sig,
    "pq_signature" => Base.encode64(pq_sig)
  })

{:error, {404, "pq_challenge_not_found", _}} =
  Credentials.enroll(%{
    "wallet_address" => eth_addr,
    "chain_id" => 8453,
    "pq_key_id" => ch["pqKeyId"],
    "nonce" => ch["nonce"],
    "message" => msg,
    "ecc_signature" => ecc_sig,
    "pq_signature" => Base.encode64(pq_sig)
  })

IO.puts("  -> 7. ScannerTarpit site-route exemption & ETS capacity bound")
ScannerTarpit.reset!()
Application.put_env(:siwa_server, :scanner_tarpit_max_entries, 3)
try do
  # Fill ETS up to cap (3 entries) with distinct remote IPs hitting recon probe
  for i <- 1..3 do
    c =
      Plug.Test.conn(:get, "/.env")
      |> Map.put(:remote_ip, {10, 0, 0, i})
      |> ScannerTarpit.call(enabled: true)

    assert.(c.status == 404, "Expected 404 under threshold, got #{c.status}")
  end

  assert.(ScannerTarpit.size() == 3, "Expected ETS size 3, got #{ScannerTarpit.size()}")

  # 4th distinct IP hitting recon probe at capacity must be shed statelessly (429) without growing ETS!
  c4 =
    Plug.Test.conn(:get, "/.env")
    |> Map.put(:remote_ip, {10, 0, 0, 4})
    |> ScannerTarpit.call(enabled: true)

  assert.(c4.status == 429, "Expected stateless 429 shed at ETS cap, got #{c4.status}")
  assert.(ScannerTarpit.size() == 3, "ETS must not grow past cap, got #{ScannerTarpit.size()}")
after
  Application.delete_env(:siwa_server, :scanner_tarpit_max_entries)
  ScannerTarpit.reset!()
end

IO.puts("  -> 8. CleanupWorker & DailyStats cold outage 503 + 15s backoff (M7)")
assert.(:ok == CleanupWorker.perform(%Oban.Job{}), "CleanupWorker should succeed")

Repo.query!("ALTER TABLE siwa_daily_stats RENAME TO siwa_daily_stats_hidden")
DailyStats.reset!()
assert.({:error, :unavailable} == DailyStats.snapshot(), "Cold outage must never return zeros")

conn_503 =
  Plug.Test.conn(:get, "/stats/daily")
  |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))

assert.(conn_503.status == 503, "GET /stats/daily cold outage must be 503")
assert.(Plug.Conn.get_resp_header(conn_503, "retry-after") == ["15"], "Expected retry-after: 15")
assert.(Plug.Conn.get_resp_header(conn_503, "cache-control") == ["no-store"], "Expected no-store")

Repo.query!("ALTER TABLE siwa_daily_stats_hidden RENAME TO siwa_daily_stats")
assert.({:error, :unavailable} == DailyStats.snapshot(), "15s backoff should hold")
DailyStats.reset!()
{:ok, recovered, :fresh} = DailyStats.snapshot()
assert.(hd(recovered["series"])["total_all_time"] == 35, "Expected full recovery")

IO.puts("  OK: smoke_elixir.exs passed all 8 sections")
