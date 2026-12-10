defmodule SiwaServer.Repo.Migrations.UpdateBillingPriceV2Constraints do
  @moduledoc """
  Relaxes `cap_cents` and `max_agents` check constraints for Price v2:
  first 500 active agents per billing period are free ($0), then $0.049 per
  agent after, so a customer may set a $0 spend cap (`cap_cents = 0`,
  `max_agents = 500`) to hard-cap at the free tier.
  """

  use Ecto.Migration

  def up do
    drop constraint(:customers, :cap_cents_at_least_minimum)

    create constraint(:customers, :cap_cents_at_least_minimum,
             check: "cap_cents IS NULL OR cap_cents >= 0"
           )

    drop constraint(:billing_periods, :cap_cents_at_least_minimum)

    create constraint(:billing_periods, :cap_cents_at_least_minimum,
             check: "cap_cents IS NULL OR cap_cents >= 0"
           )

    drop constraint(:billing_periods, :max_agents_with_cap)

    create constraint(:billing_periods, :max_agents_with_cap,
             check:
               "(cap_cents IS NULL) = (max_agents IS NULL) AND (max_agents IS NULL OR max_agents >= 500)"
           )

    alter table(:billing_periods) do
      modify :price_version, :text,
        default: "v2",
        null: false,
        from: {:text, default: "v1", null: false}
    end
  end

  def down do
    alter table(:billing_periods) do
      modify :price_version, :text,
        default: "v1",
        null: false,
        from: {:text, default: "v2", null: false}
    end

    drop constraint(:billing_periods, :max_agents_with_cap)

    create constraint(:billing_periods, :max_agents_with_cap,
             check:
               "(cap_cents IS NULL) = (max_agents IS NULL) AND (max_agents IS NULL OR max_agents >= 1000)"
           )

    drop constraint(:billing_periods, :cap_cents_at_least_minimum)

    create constraint(:billing_periods, :cap_cents_at_least_minimum,
             check: "cap_cents IS NULL OR cap_cents >= 9900"
           )

    drop constraint(:customers, :cap_cents_at_least_minimum)

    create constraint(:customers, :cap_cents_at_least_minimum,
             check: "cap_cents IS NULL OR cap_cents >= 9900"
           )
  end
end
