defmodule SiwaServer.BillingTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SiwaServer.{Billing, Customers, Repo}

  alias SiwaServer.Billing.{
    Invoices,
    Notice,
    Period,
    Price,
    Stripe,
    Subscription,
    WebhookQuarantine
  }

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    :ok
  end

  defp make_paid_customer(suffix \\ System.unique_integer([:positive])) do
    {:ok, customer} =
      Customers.create_customer("did:privy:billing-test-#{suffix}", %{
        "name" => "Billing Test #{suffix}"
      })

    customer
    |> Ecto.Changeset.change(
      stripe_customer_id: "cus_test_#{suffix}",
      stripe_subscription_id: "sub_test_#{suffix}",
      subscription_status: "active"
    )
    |> Repo.update!()
  end

  defp make_site(owner_did, audience) do
    {:ok, site} =
      Customers.create_site(owner_did, %{
        "name" => "Site #{audience}",
        "audience" => audience,
        "environment" => "production",
        "origins" => ["https://#{audience}.example"]
      })

    site
  end

  describe "Price v1 and v2 schedules" do
    test "Price v2 grants 500 free agents, $0.049/agent above, and $0 min cap" do
      assert Price.included_agents() == 500
      assert Price.included_agents("v2") == 500
      assert Price.min_cap_cents() == 0
      assert Price.min_cap_cents("v2") == 0

      assert Decimal.equal?(Price.fee_cents(0), Decimal.new("0.0"))
      assert Decimal.equal?(Price.fee_cents(500), Decimal.new("0.0"))
      assert Decimal.equal?(Price.fee_cents(501), Decimal.new("4.9"))
      assert Decimal.equal?(Price.fee_cents(1_500), Decimal.new("4900.0"))

      assert Price.within?(500, 0)
      refute Price.within?(501, 0)
      assert Price.within?(1_500, 4_900)

      assert Price.max_agents(nil) == nil
      assert Price.max_agents(0) == 500
      assert Price.max_agents(4_900) == 1_500

      assert_raise ArgumentError, fn -> Price.max_agents(-1) end
    end

    test "Price v1 grants 1,000 included agents for $99 flat, $0.099/agent above, and $99 min cap" do
      assert Price.included_agents("v1") == 1_000
      assert Price.min_cap_cents("v1") == 9_900

      assert Decimal.equal?(Price.fee_cents(0, "v1"), Decimal.new("9900.0"))
      assert Decimal.equal?(Price.fee_cents(500, "v1"), Decimal.new("9900.0"))
      assert Decimal.equal?(Price.fee_cents(1_000, "v1"), Decimal.new("9900.0"))
      assert Decimal.equal?(Price.fee_cents(1_001, "v1"), Decimal.new("9909.9"))
      assert Decimal.equal?(Price.fee_cents(1_010, "v1"), Decimal.new("9999.0"))
      assert Decimal.equal?(Price.fee_cents(2_000, "v1"), Decimal.new("19800.0"))

      refute Price.within?(0, 9_899, "v1")
      assert Price.within?(1_000, 9_900, "v1")
      refute Price.within?(1_001, 9_900, "v1")
      assert Price.within?(1_010, 9_999, "v1")

      assert Price.max_agents(nil, "v1") == nil
      assert Price.max_agents(9_900, "v1") == 1_000
      assert Price.max_agents(9_999, "v1") == 1_010
      assert Price.max_agents(19_800, "v1") == 2_000

      assert_raise ArgumentError, fn -> Price.max_agents(9_899, "v1") end
    end
  end

  describe "Billing period versioning, caps, rollover, and counting" do
    test "put_period preserves v1 price_version, upgrades provisional v1->v2 safely, and clamps low caps" do
      customer = make_paid_customer()

      # Set a $0 cap (valid while customer has no period yet) before a legacy v1 webhook arrives.
      {:ok, {customer, nil}} = Billing.set_cap(customer, %{"capCents" => 0})
      assert customer.cap_cents == 0

      now = DateTime.utc_now(:second)
      starts_at = DateTime.add(now, -3_600)
      ends_at = DateTime.add(now, 86_400 * 29)

      # Legacy v1 sync must NOT crash with ArgumentError even when customer.cap_cents < 9900.
      v1_period = Billing.put_period(customer, starts_at, ends_at, "v1")
      assert v1_period.price_version == "v1"
      assert v1_period.max_agents == 1_000

      # Upgrading the same period to v2 updates price_version and max_agents without violating active_agents <= max_agents.
      Repo.update_all(
        from(p in Period, where: p.id == ^v1_period.id),
        set: [active_agents: 600]
      )

      new_ends_at = DateTime.add(ends_at, 3_600)
      upgraded = Billing.put_period(customer, starts_at, new_ends_at, "v2")
      assert upgraded.price_version == "v2"
      assert DateTime.compare(upgraded.ends_at, new_ends_at) == :eq
      assert upgraded.max_agents == 600
    end

    test "set_cap enforces Price v1 minimum ($99) and active-agent floor on v1 periods" do
      customer = make_paid_customer()
      now = DateTime.utc_now(:second)
      starts_at = DateTime.add(now, -3_600)
      ends_at = DateTime.add(now, 86_400 * 29)

      v1_period = Billing.put_period(customer, starts_at, ends_at, "v1")
      assert v1_period.price_version == "v1"

      # Below $99 must be rejected on a v1 period.
      assert {:error, %Ecto.Changeset{} = cs} = Billing.set_cap(customer, %{"capCents" => 5_000})
      assert Keyword.has_key?(cs.errors, :capCents)

      # $99 covers 1,000 agents on v1.
      assert {:ok, {updated_cust, updated_period}} =
               Billing.set_cap(customer, %{"capCents" => 9_900})

      assert updated_cust.cap_cents == 9_900
      assert updated_period.max_agents == 1_000

      # With 1,010 active agents (fee $99.99), a $99.00 cap is rejected, while $99.99 succeeds.
      Repo.update_all(
        from(p in Period, where: p.id == ^updated_period.id),
        set: [active_agents: 1_010, max_agents: 1_500]
      )

      assert {:error, %Ecto.Changeset{} = cs2} =
               Billing.set_cap(updated_cust, %{"capCents" => 9_900})

      assert Keyword.has_key?(cs2.errors, :capCents)

      assert {:ok, {_c3, p3}} = Billing.set_cap(updated_cust, %{"capCents" => 9_999})
      assert p3.max_agents == 1_010

      # Passing nil removes the cap.
      assert {:ok, {uncapped_cust, uncapped_period}} =
               Billing.set_cap(updated_cust, %{"capCents" => nil})

      assert is_nil(uncapped_cust.cap_cents)
      assert is_nil(uncapped_period.cap_cents)
      assert is_nil(uncapped_period.max_agents)
    end

    test "provisional paid rollover inherits v1 price_version from previous ended period" do
      customer = make_paid_customer()
      now = DateTime.utc_now(:second)
      old_start = DateTime.add(now, -86_400 * 40)
      old_end = DateTime.add(now, -86_400 * 5)

      old_period = Billing.put_period(customer, old_start, old_end, "v1")
      assert old_period.price_version == "v1"

      assert {:ok, next_period} = Billing.period_to_count(customer)
      assert next_period.price_version == "v1"
      assert DateTime.compare(next_period.starts_at, old_end) == :eq
      assert DateTime.compare(next_period.ends_at, now) == :gt
    end

    test "count_agent deduplicates per period and fails closed at max_agents cap" do
      customer = make_paid_customer()
      site = make_site(customer.owner_did, "cap-site-#{System.unique_integer([:positive])}")
      now = DateTime.utc_now(:second)

      _period =
        Billing.put_period(customer, DateTime.add(now, -60), DateTime.add(now, 3_600), "v2")

      {:ok, {_c, period}} = Billing.set_cap(customer, %{"capCents" => 0})
      assert period.max_agents == 500

      # Move count to 499 so one new agent fits and the next hits the cap.
      Repo.update_all(from(p in Period, where: p.id == ^period.id), set: [active_agents: 499])

      subj1 = "eip155:8453:0x1111111111111111111111111111111111111111"
      subj2 = "eip155:8453:0x2222222222222222222222222222222222222222"

      assert {:ok, true} == Billing.count_agent(period, site, subj1)
      # Repeat for an already-counted agent still passes at cap.
      assert {:ok, false} == Billing.count_agent(period, site, subj1)
      # Distinct 501st agent is refused with 402 agent_cap_reached.
      assert {:error, {402, "agent_cap_reached", _}} = Billing.count_agent(period, site, subj2)
    end
  end

  describe "Subscription return URL and Price v1/v2 item selection" do
    test "return_url allows mixed-case HTTPS hosts in allowlist and rejects unsafe URLs" do
      origins = ["https://regents.sh", "https://template.regents.sh"]

      assert {:ok, "https://regents.sh/siwa/console"} ==
               Subscription.return_url(
                 %{"returnUrl" => "https://regents.sh/siwa/console"},
                 origins
               )

      assert {:ok, "https://REGENTS.SH/siwa/console?tab=billing"} ==
               Subscription.return_url(
                 %{"returnUrl" => "https://REGENTS.SH/siwa/console?tab=billing"},
                 origins
               )

      for bad <- [
            "http://regents.sh/billing",
            "https://evil.example/billing",
            "https://user@regents.sh/billing",
            "https://regents.sh:8443/billing",
            "javascript:alert(1)"
          ] do
        assert {:error, %Ecto.Changeset{}} =
                 Subscription.return_url(%{"returnUrl" => bad}, origins)
      end
    end

    test "select_period_price_version distinguishes primary Price v2 from legacy Price v1" do
      accepted = ["price_v2_primary", "price_v1_legacy"]

      v2_sub = %{
        "items" => %{
          "data" => [
            %{
              "price" => %{"id" => "price_v2_primary"},
              "current_period_start" => 1_700_000_000,
              "current_period_end" => 1_702_592_000
            }
          ]
        }
      }

      v1_sub = %{
        "items" => %{
          "data" => [
            %{
              "price" => %{"id" => "price_v1_legacy"},
              "current_period_start" => 1_700_000_000,
              "current_period_end" => 1_702_592_000
            }
          ]
        }
      }

      unknown_sub = %{
        "items" => %{
          "data" => [
            %{
              "price" => %{"id" => "price_unknown"},
              "current_period_start" => 1_700_000_000,
              "current_period_end" => 1_702_592_000
            }
          ]
        }
      }

      assert {:ok, 1_700_000_000, 1_702_592_000, :matched} ==
               Subscription.select_period_bounds(v2_sub, accepted)

      assert Subscription.select_period_price_version(v2_sub, accepted) == "v2"

      assert {:ok, 1_700_000_000, 1_702_592_000, :matched} ==
               Subscription.select_period_bounds(v1_sub, accepted)

      assert Subscription.select_period_price_version(v1_sub, accepted) == "v1"

      assert {:ok, 1_700_000_000, 1_702_592_000, :fallback} ==
               Subscription.select_period_bounds(unknown_sub, accepted)

      assert Subscription.select_period_price_version(unknown_sub, accepted) == "v2"
    end
  end

  describe "Invoices and Stripe helpers" do
    test "agents_billed sums quantity_decimal and falls back to integer quantity while excluding flat fees" do
      invoice = %{
        "lines" => %{
          "data" => [
            # Flat fee line: unit_amount_decimal is nil -> excluded
            %{"pricing" => %{"unit_amount_decimal" => nil}, "quantity" => 1},
            # Usage line with string quantity_decimal
            %{"pricing" => %{"unit_amount_decimal" => "4.9"}, "quantity_decimal" => "500"},
            # Usage line with integer quantity fallback when quantity_decimal is absent
            %{"pricing" => %{"unit_amount_decimal" => "4.9"}, "quantity" => 125}
          ]
        }
      }

      assert Decimal.equal?(Invoices.agents_billed(invoice), Decimal.new(625))
      assert Decimal.equal?(Invoices.agents_billed(%{}), Decimal.new(0))
    end

    test "Stripe.parse_meter_summaries handles empty, single, multi-bucket, and malformed payloads without raising" do
      assert {:ok, 0} == Stripe.parse_meter_summaries([])
      assert {:ok, 42} == Stripe.parse_meter_summaries([%{"aggregated_value" => 42}])

      # Multiple summary buckets select the latest window for `last` aggregation.
      assert {:ok, 88} ==
               Stripe.parse_meter_summaries([
                 %{"start_time" => 100, "end_time" => 200, "aggregated_value" => 50},
                 %{"start_time" => 200, "end_time" => 300, "aggregated_value" => 88},
                 %{"start_time" => 150, "end_time" => 250, "aggregated_value" => 65}
               ])

      assert {:error, {502, _}} = Stripe.parse_meter_summaries([%{"unexpected" => true}])
      assert {:error, {502, _}} = Stripe.parse_meter_summaries("not_a_list")
    end

    test "Stripe.scrub removes explicit keys and key-shaped tokens; form_pairs encodes nested maps/lists" do
      key = "rk_live_secret_value_12345"
      text = "auth failed for #{key} and whsec_test_99999 and sk_live_abc123"
      scrubbed = Stripe.scrub(text, key)

      refute String.contains?(scrubbed, "secret_value")
      refute String.contains?(scrubbed, "whsec_test_99999")
      refute String.contains?(scrubbed, "sk_live_abc123")
      assert scrubbed == "auth failed for [key] and [key] and [key]"

      pairs =
        Stripe.form_pairs(%{
          customer: "cus_123",
          ignored: nil,
          line_items: [%{price: "price_v2"}],
          metadata: %{siwa_customer_id: "cust-1"}
        })

      assert pairs == [
               {"customer", "cus_123"},
               {"line_items[0][price]", "price_v2"},
               {"metadata[siwa_customer_id]", "cust-1"}
             ]
    end
  end

  describe "Stripe webhook Notice verification, idempotency, and WebhookQuarantine replay" do
    test "Notice.verify enforces HMAC-SHA256 and 5-minute window; Notice.record deduplicates Oban jobs" do
      secret = "whsec_unit_test_secret_0001"
      now = 1_765_000_000

      payload = %{
        "id" => "evt_billing_test_#{System.unique_integer([:positive])}",
        "type" => "customer.subscription.updated",
        "data" => %{"object" => %{"object" => "subscription", "id" => "sub_abc"}}
      }

      raw = Jason.encode!(payload)
      sig = Notice.signature(raw, now, secret)
      header = "t=#{now},v1=#{sig}"

      assert :ok == Notice.verify(raw, [header], secret, now)
      assert :ok == Notice.verify(raw, [header], secret, now + 300)
      assert :error == Notice.verify(raw, [header], secret, now + 301)
      assert :error == Notice.verify(raw <> " ", [header], secret, now)
      assert :error == Notice.verify(raw, [header], "whsec_wrong", now)

      # First record enqueues exactly one NoticeWorker job; second record is a :repeat no-op.
      assert {:ok, :recorded} == Notice.record(payload)
      assert {:ok, :repeat} == Notice.record(payload)

      jobs =
        Repo.all(
          from j in Oban.Job,
            where:
              j.worker == "SiwaServer.Billing.NoticeWorker" and
                fragment("?->>'event_id' = ?", j.args, ^payload["id"])
        )

      assert length(jobs) == 1
      assert hd(jobs).args["object_id"] == "sub_abc"

      # Non-actionable event types are ignored cleanly.
      assert {:ok, :ignored} ==
               Notice.record(%{
                 "id" => "evt_ignored_1",
                 "type" => "customer.created",
                 "data" => %{"object" => %{"object" => "customer", "id" => "cus_1"}}
               })
    end

    test "WebhookQuarantine stores failed rotated-secret deliveries, deduplicates, and replays cleanly" do
      new_secret = "whsec_rotated_new_secret_0002"
      now = System.os_time(:second)
      event_id = "evt_quarantine_#{System.unique_integer([:positive])}"

      payload = %{
        "id" => event_id,
        "type" => "invoice.finalized",
        "data" => %{"object" => %{"object" => "invoice", "id" => "in_quarantine_1"}}
      }

      raw = Jason.encode!(payload)
      header = "t=#{now},v1=#{Notice.signature(raw, now, new_secret)}"

      assert {:ok, :stored} == WebhookQuarantine.quarantine("stripe", raw, [header], now: now)
      assert {:ok, :duplicate} == WebhookQuarantine.quarantine("stripe", raw, [header], now: now)

      # Replay with old secret leaves row un-replayed (still_invalid); replay with new secret records once.
      assert {:ok, %{checked: 1, replayed: 0, still_invalid: 1}} =
               WebhookQuarantine.replay_quarantine(secret: "whsec_old_secret")

      assert {:ok, %{checked: 1, replayed: 1, recorded: 1, repeats: 0, still_invalid: 0}} =
               WebhookQuarantine.replay_quarantine(secret: new_secret)

      # Second replay sees 0 pending rows.
      assert {:ok, %{checked: 0, replayed: 0}} =
               WebhookQuarantine.replay_quarantine(secret: new_secret)

      assert Repo.exists?(from e in "stripe_events", where: e.id == ^event_id)
    end
  end
end
