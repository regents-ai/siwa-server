# Behavioral smoke suite for examples/phoenix (`siwa-demo`).
# Executed via `./scripts/smoke.sh` (`make smoke`).
Code.ensure_loaded!(SiwaDemoWeb.AgentAuth)
Code.ensure_loaded!(SiwaDemoWeb.Plugs.StrictHeaders)
Code.ensure_loaded!(SiwaDemo.SiwaClient)

# 1. StrictHeaders plug sets baseline CSP, nosniff, DENY, no-referrer
c_hdr =
  Plug.Test.conn(:get, "/")
  |> SiwaDemoWeb.Plugs.StrictHeaders.call([])

unless Plug.Conn.get_resp_header(c_hdr, "x-frame-options") == ["DENY"] and
         Plug.Conn.get_resp_header(c_hdr, "x-content-type-options") == ["nosniff"] and
         Plug.Conn.get_resp_header(c_hdr, "referrer-policy") == ["no-referrer"] and
         match?([<<"default-src 'none'", _::binary>>], Plug.Conn.get_resp_header(c_hdr, "content-security-policy")) do
  raise "StrictHeaders missing expected headers: #{inspect(c_hdr.resp_headers)}"
end

# 2. Broker 400 invalid_request -> site-side 503 (never blamed on agent)
c400 =
  Plug.Test.conn(:get, "/api/hello")
  |> SiwaDemoWeb.AgentAuth.deny(%{
    reason: :siwa_http_400,
    siwa_status: 400,
    siwa_code: "invalid_request",
    siwa_message: "bad body from site"
  })

unless c400.status == 503 and Jason.decode!(c400.resp_body)["error"]["code"] == "service_unavailable" do
  raise "Expected 503 service_unavailable for broker 400, got #{c400.status} #{c400.resp_body}"
end

# 3. Broker 429 site_rate_limited -> 503 + Retry-After header preserved
c429 =
  Plug.Test.conn(:get, "/api/hello")
  |> SiwaDemoWeb.AgentAuth.deny(%{
    reason: :siwa_http_429,
    siwa_status: 429,
    siwa_code: "site_rate_limited",
    siwa_message: "slow down",
    retry_after: "42"
  })

unless c429.status == 503 and Plug.Conn.get_resp_header(c429, "retry-after") == ["42"] do
  raise "Expected 503 + retry-after=42, got #{c429.status}"
end

# 4. Broker 401 with site_* prefix -> 503 site fault
csite =
  Plug.Test.conn(:get, "/api/hello")
  |> SiwaDemoWeb.AgentAuth.deny(%{
    reason: :siwa_http_401,
    siwa_status: 401,
    siwa_code: "site_future_fault",
    siwa_message: "site issue"
  })

unless csite.status == 503 do
  raise "Expected 503 for site_* code, got #{csite.status}"
end

# 5. Broker 401 agent fault -> 401 with siwa_hint preserved
c401 =
  Plug.Test.conn(:get, "/api/hello")
  |> SiwaDemoWeb.AgentAuth.deny(%{
    reason: :siwa_http_401,
    siwa_status: 401,
    siwa_code: "receipt_expired",
    siwa_message: "expired",
    siwa_hint: "Run sign-in again."
  })

body401 = Jason.decode!(c401.resp_body)

unless c401.status == 401 and body401["error"]["code"] == "receipt_expired" and
         body401["error"]["hint"] == "Run sign-in again." do
  raise "Expected 401 receipt_expired with hint, got #{c401.status} #{c401.resp_body}"
end

IO.puts("  OK: smoke_demo.exs passed all 5 checks")
