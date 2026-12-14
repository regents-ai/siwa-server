defmodule SiwaServer.Billing.Price do
  @moduledoc """
  SIWA active-agent pricing schedules.

  Price v2 (default): the first 500 active agents per billing period are free
  ($0), and each agent past 500 adds $0.049 (4.9 cents). Worked in tenths of a
  cent, so every figure is exact: `max(0, agents - 500) * 49` tenths.

  Price v1 (legacy transition periods): $99.00 flat covers the first 1,000
  active agents, and each agent past 1,000 adds $0.099 (9.9 cents), matching
  the live graduated Price v1 (`99_000 + max(0, agents - 1_000) * 99` tenths).

  A cap is in whole cents and at least the schedule minimum ($0 under v2,
  which hard-caps a company at the 500 free agents; $99 under v1, which covers
  the first 1,000 agents). The most agents a cap pays for is the largest count
  whose fee is at most it.
  """

  @included_agents 500
  @base_tenths 0
  @agent_tenths 49
  @v1_included_agents 1_000
  @v1_base_tenths 99_000
  @v1_agent_tenths 99

  @doc "The agents included in the base/free tier each period (defaulting to current Price v2)."
  @spec included_agents(String.t()) :: pos_integer()
  def included_agents(version \\ "v2")
  def included_agents("v1"), do: @v1_included_agents
  def included_agents(_version), do: @included_agents

  @doc ~s[The smallest cap, in cents, for `version` (default `"v2"`: $0; `"v1"`: $99).]
  @spec min_cap_cents(String.t()) :: non_neg_integer()
  def min_cap_cents(version \\ "v2")
  def min_cap_cents("v1"), do: div(@v1_base_tenths, 10)
  def min_cap_cents(_version), do: div(@base_tenths, 10)

  @doc "The fee for `agents` counted in a period under `version` (default `\"v2\"`), in cents with one decimal place."
  @spec fee_cents(non_neg_integer(), String.t()) :: Decimal.t()
  def fee_cents(agents, version \\ "v2")

  def fee_cents(agents, version) when is_integer(agents) and agents >= 0,
    do: Decimal.new(1, fee_tenths(agents, version), -1)

  @doc "Whether `agents` cost at most `cap_cents` under `version` (default `\"v2\"`)."
  @spec within?(non_neg_integer(), non_neg_integer(), String.t()) :: boolean()
  def within?(agents, cap_cents, version \\ "v2"),
    do: fee_tenths(agents, version) <= cap_cents * 10

  @doc "The most agents `cap_cents` pays for under `version` (default `\"v2\"`); nil for no cap."
  @spec max_agents(non_neg_integer() | nil, String.t()) :: pos_integer() | nil
  def max_agents(cap_cents, version \\ "v2")
  def max_agents(nil, _version), do: nil

  def max_agents(cap_cents, "v1") when is_integer(cap_cents) do
    min_cap = min_cap_cents("v1")

    if cap_cents < min_cap,
      do: raise(ArgumentError, "a cap is at least #{min_cap} cents")

    @v1_included_agents + div(cap_cents * 10 - @v1_base_tenths, @v1_agent_tenths)
  end

  def max_agents(cap_cents, _version) when is_integer(cap_cents) do
    min_cap = min_cap_cents("v2")

    if cap_cents < min_cap,
      do: raise(ArgumentError, "a cap is at least #{min_cap} cents")

    @included_agents + div(cap_cents * 10 - @base_tenths, @agent_tenths)
  end

  defp fee_tenths(agents, "v1"),
    do: @v1_base_tenths + max(0, agents - @v1_included_agents) * @v1_agent_tenths

  defp fee_tenths(agents, _version),
    do: @base_tenths + max(0, agents - @included_agents) * @agent_tenths
end
