# Behavioral smoke suite for siwa-server against an ephemeral PostgreSQL DB.
# Executed via `./scripts/smoke.sh` (`make smoke`).
alias SiwaServer.{AgentRegistration, Billing, Config, Customers, DailyStats, PostQuantum.Credentials, Repo}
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

# Price v2: 500 free active agents/mo, $0.049/agent above, $0 min spend cap
assert.(SiwaServer.Billing.Price.included_agents() == 500, "Price v2 includes 500 free agents")
assert.(SiwaServer.Billing.Price.min_cap_cents() == 0, "Price v2 min cap is $0")
assert.(Decimal.equal?(SiwaServer.Billing.Price.fee_cents(500), Decimal.new("0.0")), "500 agents = $0")
assert.(Decimal.equal?(SiwaServer.Billing.Price.fee_cents(501), Decimal.new("4.9")), "501 agents = 4.9 cents")
assert.(Decimal.equal?(SiwaServer.Billing.Price.fee_cents(1_500), Decimal.new("4900.0")), "1500 agents = $49.00")
assert.(SiwaServer.Billing.Price.max_agents(0) == 500, "$0 cap allows 500 free agents")
assert.(SiwaServer.Billing.Price.max_agents(4_900) == 1_500, "$49 cap allows 1,500 agents")
{:ok, {capped_cust, capped_period}} = Billing.set_cap(paid_cust, %{"capCents" => 0})
assert.(capped_cust.cap_cents == 0 and capped_period.max_agents == 500, "$0 cap persists in DB")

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

IO.puts("  -> 6b. SIWA v3 hybrid verify, downgrade refusal, replay, lease safety & AKP JWKS")
sign_eip191 = fn priv, text ->
  d = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
  {:ok, {s64, v_bit}} = ExSecp256k1.sign_compact(d, priv)
  "0x" <> Base.encode16(s64 <> <<v_bit + 27>>, case: :lower)
end

issue_receipt = fn priv, addr ->
  {:ok, %{"code" => "nonce_issued", "data" => nonce_data}} =
    Wallet.issue_nonce(%{"wallet_address" => addr, "chain_id" => 8453, "audience" => "regents"})

  {:ok, %{"code" => "wallet_verified", "data" => v_data}} =
    Wallet.verify(%{
      "wallet_address" => addr,
      "chain_id" => 8453,
      "audience" => "regents",
      "nonce" => nonce_data["nonce"],
      "message" => nonce_data["message"],
      "signature" => sign_eip191.(priv, nonce_data["message"])
    })

  %{
    receipt: v_data["receipt"],
    key_id: v_data["keyId"],
    wallet_address: addr,
    chain_id: 8453
  }
end

enrolled_session = issue_receipt.(eth_priv, eth_addr)

ecc_signer =
  Siwa.LocalSigner.from_private_key(
    "0x" <> Base.encode16(eth_priv, case: :lower),
    "0x04" <> Base.encode16(xy, case: :lower),
    address: eth_addr
  )

# 1. Valid SIWA v3 hybrid request (sig1 + sig2) verifies, reports effectivePolicy=hybrid_both, omits lease
{:ok, hybrid_req} =
  Siwa.HybridRequestAuth.sign_request(
    %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
    enrolled_session,
    policy: :hybrid_both,
    ecc_signer: ecc_signer,
    pq_private_key: pq_priv,
    pq_key_id: ch["pqKeyId"]
  )

hybrid_params = %{
  "method" => "GET",
  "path" => "/api/hello",
  "authority" => "regents.sh",
  "headers" => hybrid_req.headers,
  "lease" => true
}

{:ok, %{"code" => "http_envelope_valid", "data" => h_data}} =
  HttpVerifier.verify(hybrid_params, "regents")

assert.(h_data["effectivePolicy"] == "hybrid_both", "Expected effectivePolicy hybrid_both, got #{inspect(h_data)}")
assert.(h_data["pqKeyId"] == ch["pqKeyId"], "Expected pqKeyId match")
assert.(not Map.has_key?(h_data, "leaseExpiresAt"), "PQ-enrolled agent must NEVER receive an ECC-only lease")

# 2. Replaying the exact same hybrid request fails with 409 request_replayed
{:error, {409, "request_replayed", _}} = HttpVerifier.verify(hybrid_params, "regents")

# 3. Classical-only downgrade attempt for the PQ-enrolled wallet fails closed with 401 algorithm_downgrade_refused
{:ok, downgrade_req} =
  Siwa.RequestAuth.sign_request(
    %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
    enrolled_session,
    ecc_signer
  )

{:error, {401, "algorithm_downgrade_refused", _}} =
  HttpVerifier.verify(
    %{
      "method" => "GET",
      "path" => "/api/hello",
      "authority" => "regents.sh",
      "headers" => downgrade_req.headers
    },
    "regents"
  )

# 4. Tampered ML-DSA-65 sig2 fails closed with 401 pq_signature_invalid
{:ok, hybrid_req2} =
  Siwa.HybridRequestAuth.sign_request(
    %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
    enrolled_session,
    policy: :hybrid_both,
    ecc_signer: ecc_signer,
    pq_private_key: pq_priv,
    pq_key_id: ch["pqKeyId"]
  )

[sig1_part, sig2_part] = String.split(hybrid_req2.headers["x-siwa-signature"], ", ", parts: 2)
"sig2=:" <> rest_b64 = sig2_part
raw_sig2 = rest_b64 |> String.trim_trailing(":") |> Base.decode64!()
<<first_byte, tail::binary>> = raw_sig2
tampered_sig2 = "sig2=:" <> Base.encode64(<<Bitwise.bxor(first_byte, 0xFF), tail::binary>>) <> ":"

{:error, {401, "pq_signature_invalid", _}} =
  HttpVerifier.verify(
    %{
      "method" => "GET",
      "path" => "/api/hello",
      "authority" => "regents.sh",
      "headers" => Map.put(hybrid_req2.headers, "x-siwa-signature", "#{sig1_part}, #{tampered_sig2}")
    },
    "regents"
  )

# 5. Unenrolled v2 wallet still succeeds on ecc_only AND receives a lease when requested
v2_priv = :crypto.strong_rand_bytes(32)
{:ok, <<4, v2_xy::binary-size(64)>>} = ExSecp256k1.create_public_key(v2_priv)
<<_::binary-size(12), v2_addr_bytes::binary-size(20)>> = ExKeccak.hash_256(v2_xy)
v2_addr = "0x" <> Base.encode16(v2_addr_bytes, case: :lower)
v2_session = issue_receipt.(v2_priv, v2_addr)

v2_signer =
  Siwa.LocalSigner.from_private_key(
    "0x" <> Base.encode16(v2_priv, case: :lower),
    "0x04" <> Base.encode16(v2_xy, case: :lower),
    address: v2_addr
  )

{:ok, v2_req} =
  Siwa.RequestAuth.sign_request(
    %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
    v2_session,
    v2_signer
  )

{:ok, %{"code" => "http_envelope_valid", "data" => v2_data}} =
  HttpVerifier.verify(
    %{
      "method" => "GET",
      "path" => "/api/hello",
      "authority" => "regents.sh",
      "headers" => v2_req.headers,
      "lease" => true
    },
    "regents"
  )

assert.(v2_data["effectivePolicy"] == "ecc_only", "Unenrolled wallet must verify as ecc_only")
assert.(not Map.has_key?(v2_data, "pqKeyId"), "Unenrolled wallet must omit pqKeyId")
assert.(is_binary(v2_data["leaseExpiresAt"]), "Unenrolled EOA wallet must still receive lease")

# 6. HelloCard JWKS publishes dual Ed25519 OKP + ML-DSA-65 AKP when SIWA_CARD_PQ_KEYS is configured
orig_siwa_hc = Application.fetch_env!(:siwa_server, :siwa)
ed_seed = :crypto.strong_rand_bytes(32)
Application.put_env(
  :siwa_server,
  :siwa,
  orig_siwa_hc |> Keyword.put(:card_keys, [ed_seed]) |> Keyword.put(:card_pq_keys, [{pq_pub, pq_priv}])
)
try do
  %{"keys" => [okp_jwk, akp_jwk]} = SiwaServer.HelloCard.jwks()
  assert.(okp_jwk["kty"] == "OKP" and okp_jwk["alg"] == "EdDSA", "First JWK must be Ed25519 OKP")
  assert.(akp_jwk["kty"] == "AKP" and akp_jwk["alg"] == "ML-DSA-65", "Second JWK must be ML-DSA-65 AKP")
  assert.(byte_size(Base.url_decode64!(akp_jwk["pub"], padding: false)) == 1_952, "AKP pub must be 1,952 bytes")
after
  Application.put_env(:siwa_server, :siwa, orig_siwa_hc)
end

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
assert.(hd(recovered["series"])["total_all_time"] == 37, "Expected full recovery (35 + 2 from section 6b)")

IO.puts("  -> 9. Legacy shared_identity_* retired, internal site provisioning & customer conversion")
%{rows: [[r1, r2, r3]]} =
  Repo.query!(
    "SELECT to_regclass('public.shared_identity_records'), to_regclass('public.shared_identity_registration_intents'), to_regclass('public.shared_identity_siwa_nonces')"
  )

assert.(is_nil(r1) and is_nil(r2) and is_nil(r3), "All three shared_identity_* tables must be dropped")

provisioned = Customers.provision_internal_sites!()
assert.(Enum.any?(provisioned, &(&1.audience == "regents")), "Internal regents site must be provisioned")
internal_key = Customers.issue_internal_site_key!("regents")
assert.(String.starts_with?(internal_key, "siwa_sk_live_"), "Internal site key must be siwa_sk_live_*")

# Verify internal site key works even when SIWA_ALLOW_KEYLESS_VERIFY=false!
orig_siwa_int = Application.fetch_env!(:siwa_server, :siwa)
Application.put_env(:siwa_server, :siwa, Keyword.put(orig_siwa_int, :allow_keyless_verify, false))
try do
  {:ok, int_req} =
    Siwa.RequestAuth.sign_request(
      %{method: "GET", path: "/api/agents/v1/whoami", authority: "regents.sh", headers: %{}},
      v2_session,
      v2_signer
    )

  {:ok, %{"code" => "http_envelope_valid", "data" => int_data}} =
    HttpVerifier.verify_for_key(
      %{
        "method" => "GET",
        "path" => "/api/agents/v1/whoami",
        "authority" => "regents.sh",
        "headers" => int_req.headers
      },
      internal_key,
      "regents"
    )

  assert.(int_data["subject"] == "eip155:8453:#{v2_addr}", "Internal keyed verify must return subject")
  assert.(int_data["usage"]["activeThisPeriod"] == true, "Internal keyed verify must return usage")
after
  Application.put_env(:siwa_server, :siwa, orig_siwa_int)
end

converted = Customers.convert_customer_to_internal!(paid_cust.id)
assert.(converted.kind == :internal and is_nil(converted.stripe_customer_id), "Customer must convert cleanly to :internal")
{:ok, _int_period} = Billing.period_to_count(converted)

IO.puts("  -> 10. Price v1/v2 reconciliation, Config.Stripe redaction & Readiness RPC decoupling")
alias SiwaServer.Billing.Price
assert.(Decimal.equal?(Price.fee_cents(500, "v2"), Decimal.new("0.0")), "v2 500 agents must be 0.0 cents")
assert.(Decimal.equal?(Price.fee_cents(600, "v2"), Decimal.new("490.0")), "v2 600 agents must be 490.0 cents")
assert.(Decimal.equal?(Price.fee_cents(1_000, "v1"), Decimal.new("9900.0")), "v1 1,000 agents must be 9900.0 cents")
assert.(Decimal.equal?(Price.fee_cents(1_010, "v1"), Decimal.new("9999.0")), "v1 1,010 agents must be 9999.0 cents")
assert.(Price.included_agents("v1") == 1_000 and Price.included_agents("v2") == 500, "included_agents must dispatch on version")
assert.(Price.min_cap_cents("v1") == 9_900 and Price.min_cap_cents("v2") == 0, "min_cap_cents must dispatch on version")
assert.(Price.max_agents(9_900, "v1") == 1_000 and Price.max_agents(0, "v2") == 500, "max_agents must dispatch on version")

orig_stripe = Application.fetch_env!(:siwa_server, :stripe)
Application.put_env(:siwa_server, :stripe,
  secret_key: "sk_test_supersecret_never_print",
  webhook_secret: "whsec_supersecret_never_print",
  price_id: "price_test_1",
  accepted_price_ids: ["price_test_1"],
  meter_event_name: "siwa_active_agents",
  portal_origins: ["https://regents.sh"]
)
try do
  {:ok, stripe_cfg} = Config.stripe()
  inspected = inspect(stripe_cfg)
  assert.(not String.contains?(inspected, "sk_test_supersecret"), "Config.Stripe inspect must redact secret_key")
  assert.(not String.contains?(inspected, "whsec_supersecret"), "Config.Stripe inspect must redact webhook_secret")
  assert.(stripe_cfg.price_id == "price_test_1", "Config.Stripe struct fields must still be readable")
after
  Application.put_env(:siwa_server, :stripe, orig_stripe)
end

IO.puts("  -> 11. Zero-downtime per-origin proofs, site policies, agent denylist & request inspector")
did_pol = "did:privy:smoke-policy-owner"
{:ok, _pol_cust} = Customers.create_customer(did_pol, %{"name" => "Policy Corp"})
{:ok, pol_site} =
  Customers.create_site(did_pol, %{
    "name" => "Live API",
    "audience" => "policy-live",
    "environment" => "production",
    "origins" => ["https://api1.policy.example"]
  })

# Mark origin 1 verified directly (simulating passing /.well-known/siwa-site.txt check)
now_sec = DateTime.utc_now(:second)
pol_site =
  pol_site
  |> Ecto.Changeset.change(
    origin_proof: :verified,
    verified_origins: ["https://api1.policy.example"],
    origin_proof_verified_at: now_sec
  )
  |> Repo.update!()

# Adding a second unverified origin MUST keep origin 1 verified & usable!
{:ok, pol_site2} =
  Customers.update_site(did_pol, pol_site.id, %{
    "origins" => ["https://api1.policy.example", "https://api2.policy.example"]
  })

assert.(SiwaServer.Audiences.usable?(pol_site2), "Production site must stay usable when origin 1 is already verified")
assert.(SiwaServer.Customers.Site.active_origins(pol_site2) == ["https://api1.policy.example"], "Only verified origins may serve traffic")
assert.(SiwaServer.Customers.Site.pending_origins(pol_site2) == ["https://api2.policy.example"], "New origin must be pending")

# Removing the pending origin restores origin_proof to :verified without re-proving!
{:ok, pol_site3} =
  Customers.update_site(did_pol, pol_site2.id, %{
    "origins" => ["https://api1.policy.example"]
  })

assert.(pol_site3.origin_proof == :verified, "Removing pending origin must keep site :verified")

# Sandbox site for testing policies, denylist, and Live Request Inspector
{:ok, sb_site} =
  Customers.create_site(did_pol, %{
    "name" => "Sandbox Policy",
    "audience" => "policy-sb",
    "environment" => "sandbox",
    "origins" => ["http://localhost:4123"]
  })

{:ok, {sb_key, _sb_cred}} = Customers.create_key(did_pol, sb_site.id)

{:ok, sb_nonce} = Wallet.issue_nonce(%{"wallet_address" => v2_addr, "chain_id" => 8453, "audience" => "policy-sb"})
{:ok, sb_sig} = Siwa.LocalSigner.sign_message(v2_signer, sb_nonce["data"]["message"])
{:ok, sb_verified} =
  Wallet.verify(%{
    "wallet_address" => v2_addr,
    "chain_id" => 8453,
    "audience" => "policy-sb",
    "nonce" => sb_nonce["data"]["nonce"],
    "message" => sb_nonce["data"]["message"],
    "signature" => sb_sig
  })
sb_receipt = sb_verified["data"]["receipt"]
sb_session = %{receipt: sb_receipt, key_id: v2_addr, wallet_address: v2_addr, chain_id: 8453}
sb_subject = "eip155:8453:#{v2_addr}"

# Enable requirePqHybrid policy -> classical v2 request must be refused 403 site_policy_pq_required
{:ok, _} = Customers.update_site(did_pol, sb_site.id, %{"policies" => %{"requirePqHybrid" => true}})
{:ok, pol_req1} = Siwa.RequestAuth.sign_request(%{method: "GET", path: "/secret?token=abc", authority: "localhost:4123", headers: %{}}, sb_session, v2_signer)
{:error, {403, "site_policy_pq_required", _}} =
  HttpVerifier.verify_for_key(
    %{"method" => "GET", "path" => "/secret?token=abc", "authority" => "localhost:4123", "headers" => pol_req1.headers},
    sb_key,
    "policy-sb"
  )

# Turn off policy, block agent -> must be refused 403 agent_blocked
{:ok, _} = Customers.update_site(did_pol, sb_site.id, %{"policies" => %{"requirePqHybrid" => false}})
{:ok, blk} = Customers.block_agent(did_pol, sb_site.id, %{"kind" => "subject", "value" => sb_subject, "reason" => "abuse test"})
{:ok, pol_req2} = Siwa.RequestAuth.sign_request(%{method: "GET", path: "/items?secret=1", authority: "localhost:4123", headers: %{}}, sb_session, v2_signer)
{:error, {403, "agent_blocked", _}} =
  HttpVerifier.verify_for_key(
    %{"method" => "GET", "path" => "/items?secret=1", "authority" => "localhost:4123", "headers" => pol_req2.headers},
    sb_key,
    "policy-sb"
  )

# Unblock agent -> succeeds AND returns verifier-signed read lease when SIWA_CARD_KEYS set
{:ok, _} = Customers.unblock_agent(did_pol, sb_site.id, blk.id)
orig_siwa_lease = Application.fetch_env!(:siwa_server, :siwa)
card_seed = :crypto.strong_rand_bytes(32)
Application.put_env(:siwa_server, :siwa, Keyword.put(orig_siwa_lease, :card_keys, [card_seed]))
try do
  {:ok, pol_req3} = Siwa.RequestAuth.sign_request(%{method: "GET", path: "/items?foo=bar", authority: "localhost:4123", headers: %{}}, sb_session, v2_signer)
  {:ok, %{"code" => "http_envelope_valid", "data" => lease_data}} =
    HttpVerifier.verify_for_key(
      %{"method" => "GET", "path" => "/items?foo=bar", "authority" => "localhost:4123", "headers" => pol_req3.headers, "lease" => true},
      sb_key,
      "policy-sb"
    )
  assert.(is_binary(lease_data["leaseExpiresAt"]), "Expected leaseExpiresAt on GET with lease: true")
  assert.(is_binary(lease_data["leaseToken"]) and length(String.split(lease_data["leaseToken"], ".")) == 3, "Expected compact Ed25519 JWS leaseToken")
after
  Application.put_env(:siwa_server, :siwa, orig_siwa_lease)
end

# Check Live Request Inspector recorded all 3 events with query strings stripped!
{:ok, sb_events} = Customers.list_site_events(did_pol, sb_site.id, %{"limit" => "10"})
assert.(length(sb_events) == 3, "Expected 3 recorded inspector events, got #{length(sb_events)}")
assert.(Enum.all?(sb_events, &(not String.contains?(&1.path, "?"))), "Inspector must strip query strings from paths")
assert.(hd(sb_events).outcome == :verified, "Most recent event must be :verified")

IO.puts("  -> 12. SIWA v3 PQ Lifecycle: status, rotate, revoke, last-key guard & monotonic upgrade")
alias SiwaServer.PostQuantum.Lifecycle
pq_priv = :crypto.strong_rand_bytes(32)
{:ok, <<4, pq_xy::binary-size(64)>>} = ExSecp256k1.create_public_key(pq_priv)
<<_::binary-size(12), pq_addr_bytes::binary-size(20)>> = ExKeccak.hash_256(pq_xy)
pq_addr = "0x" <> Base.encode16(pq_addr_bytes, case: :lower)

pq_signer =
  Siwa.LocalSigner.from_private_key(
    "0x" <> Base.encode16(pq_priv, case: :lower),
    "0x04" <> Base.encode16(pq_xy, case: :lower),
    address: pq_addr
  )

{:ok, %{"data" => st0}} = Lifecycle.status(%{"wallet_address" => pq_addr, "chain_id" => "8453"})
assert.(st0["effectivePolicy"] == "ecc_only" and st0["activeCredentials"] == [], "Unenrolled agent must be ecc_only")

# Enroll key 1
{k1_pub, k1_priv} = :crypto.generate_key(:mldsa65, [])
{:ok, %{"data" => en_ch}} =
  Credentials.issue_enrollment_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "algorithm" => "mldsa65",
    "public_key" => Base.encode64(k1_pub)
  })
{:ok, en_ecc} = Siwa.LocalSigner.sign_message(pq_signer, en_ch["message"])
en_pq = :crypto.sign(:mldsa65, :none, en_ch["pqSigningPrefix"] <> en_ch["message"], k1_priv)
{:ok, %{"code" => "pq_credential_enrolled", "data" => en_data}} =
  Credentials.enroll(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "pq_key_id" => en_ch["pqKeyId"],
    "nonce" => en_ch["nonce"],
    "message" => en_ch["message"],
    "ecc_signature" => en_ecc,
    "pq_signature" => Base.encode64(en_pq)
  })
k1_id = en_data["pqKeyId"]

# Refusing to revoke the ONLY active PQ key prevents downgrade-by-revocation!
{:error, {409, "pq_last_credential_cannot_revoke", _}} =
  Lifecycle.issue_revoke_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "revoke_pq_key_id" => k1_id,
    "authorizing_pq_key_id" => k1_id
  })

# Rotate with overlap (revoke_previous: false) to key 2
{k2_pub, k2_priv} = :crypto.generate_key(:mldsa65, [])
{:ok, %{"data" => rot_ch}} =
  Lifecycle.issue_rotate_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "current_pq_key_id" => k1_id,
    "algorithm" => "mldsa65",
    "new_public_key" => Base.encode64(k2_pub),
    "revoke_previous" => false
  })
{:ok, rot_ecc} = Siwa.LocalSigner.sign_message(pq_signer, rot_ch["message"])
rot_cur = :crypto.sign(:mldsa65, :none, rot_ch["currentPqSigningPrefix"] <> rot_ch["message"], k1_priv)
rot_new = :crypto.sign(:mldsa65, :none, rot_ch["newPqSigningPrefix"] <> rot_ch["message"], k2_priv)
{:ok, %{"code" => "pq_credential_rotated", "data" => rot_data}} =
  Lifecycle.rotate(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "current_pq_key_id" => k1_id,
    "new_pq_key_id" => rot_ch["newPqKeyId"],
    "revoke_previous" => false,
    "nonce" => rot_ch["nonce"],
    "message" => rot_ch["message"],
    "current_pq_signature" => Base.encode64(rot_cur),
    "new_pq_signature" => Base.encode64(rot_new),
    "ecc_signature" => rot_ecc
  })
k2_id = rot_data["newPqKeyId"]
assert.(rot_data["previousRevoked"] == false, "Overlap rotation must leave previous key active")

# Now revoke key 1 using surviving key 2!
{:ok, %{"data" => rev_ch}} =
  Lifecycle.issue_revoke_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "revoke_pq_key_id" => k1_id,
    "authorizing_pq_key_id" => k2_id
  })
{:ok, rev_ecc} = Siwa.LocalSigner.sign_message(pq_signer, rev_ch["message"])
rev_pq = :crypto.sign(:mldsa65, :none, rev_ch["pqSigningPrefix"] <> rev_ch["message"], k2_priv)
{:ok, %{"code" => "pq_credential_revoked"}} =
  Lifecycle.revoke(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "revoke_pq_key_id" => k1_id,
    "authorizing_pq_key_id" => k2_id,
    "nonce" => rev_ch["nonce"],
    "message" => rev_ch["message"],
    "pq_signature" => Base.encode64(rev_pq),
    "ecc_signature" => rev_ecc
  })

# Monotonically upgrade key 2 to pq_only, then verify downgrade attempt is refused!
{:ok, %{"data" => pol_ch}} =
  Lifecycle.issue_policy_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "pq_key_id" => k2_id,
    "target_policy" => "pq_only"
  })
{:ok, pol_ecc} = Siwa.LocalSigner.sign_message(pq_signer, pol_ch["message"])
pol_pq = :crypto.sign(:mldsa65, :none, pol_ch["pqSigningPrefix"] <> pol_ch["message"], k2_priv)
{:ok, %{"code" => "pq_policy_updated", "data" => %{"policy" => "pq_only"}}} =
  Lifecycle.upgrade_policy(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "pq_key_id" => k2_id,
    "target_policy" => "pq_only",
    "nonce" => pol_ch["nonce"],
    "message" => pol_ch["message"],
    "pq_signature" => Base.encode64(pol_pq),
    "ecc_signature" => pol_ecc
  })

{:error, {409, "algorithm_downgrade_refused", _}} =
  Lifecycle.issue_policy_challenge(%{
    "wallet_address" => pq_addr,
    "chain_id" => 8453,
    "pq_key_id" => k2_id,
    "target_policy" => "hybrid_both"
  })

{:ok, %{"data" => st_final}} = Lifecycle.status(%{"wallet_address" => pq_addr, "chain_id" => "8453"})
assert.(st_final["effectivePolicy"] == "pq_only" and length(st_final["activeCredentials"]) == 1 and st_final["revokedCount"] == 1, "Final PQ status must reflect pq_only, 1 active, 1 revoked")

IO.puts("  -> 13. Hello Card verification, per-site rich agent roster & daily activity stats")
orig_siwa_hc = Application.fetch_env!(:siwa_server, :siwa)
ed_seed = :crypto.strong_rand_bytes(32)
{pq_hc_pub, pq_hc_priv} = :crypto.generate_key(:mldsa65, [])
Application.put_env(
  :siwa_server,
  :siwa,
  orig_siwa_hc
  |> Keyword.put(:card_keys, [ed_seed])
  |> Keyword.put(:card_pq_keys, [{pq_hc_pub, pq_hc_priv}])
)

try do
  now_hc = DateTime.utc_now() |> DateTime.truncate(:second)
  hc_claims = %{
    "cardId" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
    "subject" => sb_subject,
    "name" => "Smoke Agent",
    "person" => "rg_person_smoke_42",
    "pairedAt" => DateTime.to_iso8601(now_hc),
    "pairedOn" => "regents",
    "issuedAt" => DateTime.to_iso8601(now_hc),
    "expiresAt" => now_hc |> DateTime.add(3600) |> DateTime.to_iso8601()
  }

  # Sign an EdDSA Hello Card using the exact same compact JWS format as HelloCard.issue/2
  ed_jwk = hd(SiwaServer.HelloCard.jwks()["keys"])
  hdr_ed = Base.url_encode64(Jason.encode!(%{"alg" => "EdDSA", "typ" => "siwa-hello-card+jws", "kid" => ed_jwk["kid"]}), padding: false)
  pay_ed = Base.url_encode64(Jason.encode!(hc_claims), padding: false)
  sig_ed = :crypto.sign(:eddsa, :none, hdr_ed <> "." <> pay_ed, [ed_seed, :ed25519])
  ed_card = hdr_ed <> "." <> pay_ed <> "." <> Base.url_encode64(sig_ed, padding: false)

  {:ok, verified_ed} = SiwaServer.HelloCard.verify(ed_card, sb_subject)
  assert.(verified_ed["person"] == "rg_person_smoke_42" and verified_ed["pairedOn"] == "regents" and verified_ed["alg"] == "EdDSA", "EdDSA HelloCard.verify must succeed")

  # Wrong subject must fail closed
  {:error, :invalid_hello_card_claims} = SiwaServer.HelloCard.verify(ed_card, "eip155:8453:0x0000000000000000000000000000000000000099")

  # Verify an ML-DSA-65 Hello Card too
  pq_jwk = Enum.find(SiwaServer.HelloCard.jwks()["keys"], &(&1["alg"] == "ML-DSA-65"))
  hdr_pq = Base.url_encode64(Jason.encode!(%{"alg" => "ML-DSA-65", "typ" => "siwa-hello-card+jws", "kid" => pq_jwk["kid"]}), padding: false)
  sig_pq_hc = :crypto.sign(:mldsa65, :none, hdr_pq <> "." <> pay_ed, pq_hc_priv)
  pq_card = hdr_pq <> "." <> pay_ed <> "." <> Base.url_encode64(sig_pq_hc, padding: false)
  {:ok, verified_pq_hc} = SiwaServer.HelloCard.verify(pq_card, sb_subject)
  assert.(verified_pq_hc["alg"] == "ML-DSA-65" and verified_pq_hc["name"] == "Smoke Agent", "ML-DSA-65 HelloCard.verify must succeed")

  # Send a signed HTTP request carrying x-siwa-hello-card to sb_site and verify roster + stats + event capture!
  {:ok, hc_req} = Siwa.RequestAuth.sign_request(%{method: "GET", path: "/api/hc-check", authority: "localhost:4123", headers: %{}}, sb_session, v2_signer)
  hc_headers = Map.put(hc_req.headers, "x-siwa-hello-card", ed_card)
  {:ok, %{"data" => hc_data}} =
    HttpVerifier.verify_for_key(
      %{"method" => "GET", "path" => "/api/hc-check", "authority" => "localhost:4123", "headers" => hc_headers},
      sb_key,
      "policy-sb"
    )
  assert.(is_map(hc_data["helloCard"]) and hc_data["helloCard"]["person"] == "rg_person_smoke_42", "http-verify must return verified helloCard")

  {:ok, sb_roster} = Customers.list_site_agents(did_pol, sb_site.id, %{})
  hc_agent = Enum.find(sb_roster, &(&1.subject == sb_subject))
  assert.(not is_nil(hc_agent) and hc_agent.verified_requests >= 1 and hc_agent.hello_card_paired_on == "regents" and hc_agent.hello_card_person == "rg_person_smoke_42", "SiteAgent roster must capture request counts and Hello Card metadata")

  {:ok, sb_stats} = Customers.site_stats(did_pol, sb_site.id, %{"days" => "7"})
  assert.(length(sb_stats["series"]) == 7 and sb_stats["totals"]["verifiedRequests"] >= 1 and sb_stats["totals"]["distinctAgents"] >= 1, "SiteDailyStat must return 7-day series and positive totals")

  {:ok, sb_events_latest} = Customers.list_site_events(did_pol, sb_site.id, %{"limit" => "5"})
  hc_ev = Enum.find(sb_events_latest, &(&1.path == "/api/hc-check"))
  assert.(not is_nil(hc_ev) and hc_ev.hello_card_paired_on == "regents" and hc_ev.hello_card_person == "rg_person_smoke_42", "SiteVerificationEvent must persist Hello Card metadata")

  IO.puts("  -> 14. GET /api/shared/siwa/lease-state, 60s PQ leaseToken & policyVersion drift")
  conn_ls_unauth =
    Plug.Test.conn(:get, "/api/shared/siwa/lease-state")
    |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))
  assert.(conn_ls_unauth.status == 401, "lease-state without server key must return 401")

  conn_ls1 =
    Plug.Test.conn(:get, "/api/shared/siwa/lease-state")
    |> Plug.Conn.put_req_header("authorization", "Bearer #{sb_key}")
    |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))
  assert.(conn_ls1.status == 200, "lease-state with valid key must return 200, got #{conn_ls1.status}")
  ls1 = Jason.decode!(conn_ls1.resp_body)["data"]
  assert.(ls1["siteId"] == sb_site.id and ls1["leaseSeconds"] == 60, "lease-state must advertise 60s lease")
  assert.(is_binary(ls1["policyVersion"]) and byte_size(ls1["policyVersion"]) == 64, "policyVersion must be sha256 hex")
  assert.(ls1["blockedSubjects"] == [], "blockedSubjects starts empty")

  # Verify PQ-enrolled hybrid_both read with lease: true returns pqPublicKey + policyVersion in data & leaseToken JWS
  {:ok, %{"data" => pq_nonce}} = Wallet.issue_nonce(%{"wallet_address" => pq_addr, "chain_id" => 8453, "audience" => "policy-sb"})
  {:ok, pq_login_sig} = Siwa.LocalSigner.sign_message(pq_signer, pq_nonce["message"])
  {:ok, %{"data" => pq_ver}} =
    Wallet.verify(%{
      "wallet_address" => pq_addr,
      "chain_id" => 8453,
      "audience" => "policy-sb",
      "nonce" => pq_nonce["nonce"],
      "message" => pq_nonce["message"],
      "signature" => pq_login_sig
    })
  pq_session = %{receipt: pq_ver["receipt"], key_id: pq_ver["keyId"], wallet_address: pq_addr, chain_id: 8453}
  {:ok, pq_read_req} =
    Siwa.HybridRequestAuth.sign_request(
      %{method: "GET", path: "/api/pq-lease", authority: "localhost:4123", headers: %{}},
      pq_session,
      policy: :pq_only,
      pq_private_key: k2_priv,
      pq_key_id: k2_id
    )
  {:ok, %{"data" => pq_lease_data}} =
    HttpVerifier.verify_for_key(
      %{"method" => "GET", "path" => "/api/pq-lease", "authority" => "localhost:4123", "headers" => pq_read_req.headers, "lease" => true},
      sb_key,
      "policy-sb"
    )
  expected_k2_b64 = Base.url_encode64(k2_pub, padding: false)
  assert.(pq_lease_data["pqPublicKey"] == expected_k2_b64, "http-verify must return base64url pqPublicKey")
  assert.(pq_lease_data["policyVersion"] == ls1["policyVersion"], "http-verify policyVersion must match /lease-state")
  assert.(is_binary(pq_lease_data["leaseToken"]), "PQ read lease must include signed leaseToken JWS")
  [_, lease_pay_b64, _] = String.split(pq_lease_data["leaseToken"], ".")
  lease_claims = lease_pay_b64 |> Base.url_decode64!(padding: false) |> Jason.decode!()
  assert.(lease_claims["pqPublicKey"] == expected_k2_b64 and lease_claims["policyVersion"] == ls1["policyVersion"] and lease_claims["effectivePolicy"] == "pq_only", "leaseToken JWS must bind pqPublicKey, policyVersion, and effectivePolicy")

  # Blocking an agent must immediately change policyVersion and appear in /lease-state
  {:ok, block_row} = Customers.block_agent(did_pol, sb_site.id, %{"kind" => "subject", "value" => sb_subject, "reason" => "smoke"})
  conn_ls2 =
    Plug.Test.conn(:get, "/api/shared/siwa/lease-state")
    |> Plug.Conn.put_req_header("authorization", "Bearer #{sb_key}")
    |> SiwaServerWeb.Endpoint.call(SiwaServerWeb.Endpoint.init([]))
  ls2 = Jason.decode!(conn_ls2.resp_body)["data"]
  assert.(ls2["policyVersion"] != ls1["policyVersion"], "blocking an agent must change policyVersion")
  assert.(sb_subject in ls2["blockedSubjects"], "blocked agent must appear in /lease-state blockedSubjects")
  {:ok, _} = Customers.unblock_agent(did_pol, sb_site.id, block_row.id)
after
  Application.put_env(:siwa_server, :siwa, orig_siwa_hc)
end

IO.puts("  OK: smoke_elixir.exs passed all 14 sections")
