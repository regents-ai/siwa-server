defmodule SiwaServer.Billing.Price do
  @moduledoc """
  SIWA active-agent pricing schedules.

  Price v2 (default): the first 500 active agents per billing period are free
  ($0), and each agent past 500 adds $0.049 (4.9 cents). Worked in tenths of a
  cent, so every figure is exact: `max(0, agents - 500) * 49` tenths.

  Price v1 (legacy transition periods): $99.00 flat base plus $0.099 (9.9 cents)
  per active agent (`99_000 + agents * 99` tenths).

  A cap is in whole cents and at least $0 (0 cents, which hard-caps a company
  at the 500 free agents under v2). The most agents a cap pays for is the
  largest count whose fee is at most it.
  """

  @included_agents 500
  @base_tenths 0
  @agent_tenths 49
  @v1_base_tenths 99_000
  @v1_agent_tenths 99

  @doc "The agents the free tier covers each period (defaulting to current Price v2)."
  @spec included_agents(String.t()) :: non_neg_integer()
  def included_agents(version \\ "v2")
  def included_agents("v1"), do: 0
  def included_agents(_version), do: @included_agents

  @doc "The smallest cap, in cents: $0 (hard-capped at the free tier)."
  @spec min_cap_cents() :: non_neg_integer()
  def min_cap_cents, do: div(@base_tenths, 10)

  @doc "The fee for `agents` counted in a period under `version` (default `\"v2\"`), in cents with one decimal place."
  @spec fee_cents(non_neg_integer(), String.t()) :: Decimal.t()
  def fee_cents(agents, version \\ "v2")

  def fee_cents(agents, version) when is_integer(agents) and agents >= 0,
    do: Decimal.new(1, fee_tenths(agents, version), -1)

  @doc "Whether `agents` cost at most `cap_cents`."
  @spec within?(non_neg_integer(), non_neg_integer()) :: boolean()
  def within?(agents, cap_cents), do: fee_tenths(agents, "v2") <= cap_cents * 10

  @doc "The most agents `cap_cents` pays for; nil for no cap."
  @spec max_agents(non_neg_integer() | nil) :: pos_integer() | nil
  def max_agents(nil), do: nil

  def max_agents(cap_cents) when is_integer(cap_cents) do
    if cap_cents < min_cap_cents(),
      do: raise(ArgumentError, "a cap is at least #{min_cap_cents()} cents")

    @included_agents + div(cap_cents * 10 - @base_tenths, @agent_tenths)
  end

  defp fee_tenths(agents, "v1"), do: @v1_base_tenths + agents * @v1_agent_tenths

  defp fee_tenths(agents, _version),
    do: @base_tenths + max(0, agents - @included_agents) * @agent_tenths
end
