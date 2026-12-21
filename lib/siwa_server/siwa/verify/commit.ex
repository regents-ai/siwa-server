defmodule SiwaServer.Siwa.Verify.Commit do
  @moduledoc """
  Stage 2 of HTTP request verification (`SiwaServer.Siwa.HttpVerifier`): minimal
  atomic database commit coupling single-use replay consumption with production
  monthly active-agent billing.

  Lock hold time is minimized to the single PostgreSQL transaction:
    * Sandbox and keyless requests execute only `ReplayStore.consume/2`.
    * Production keyed sites execute `ReplayStore.consume/2` +
      `Billing.period_to_count/1` + `Billing.count_agent/3` in one transaction so
      a `402 billing_required` / `402 agent_cap_reached` refusal rolls back the
      replay key cleanly.
    * `Billing.remember_counted/2` populates `Billing.AgentCache` strictly
      AFTER `Repo.transact/1` commits so a rolled-back or failed commit never
      pollutes the ETS membership cache.
  """

  alias SiwaServer.{Billing, Repo}
  alias SiwaServer.Customers.{Customer, Site}
  alias SiwaServer.Siwa.ReplayStore

  require Logger

  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  @doc "Consumes a single-use replay key for keyless or self-addressed checks."
  @spec consume_keyless({String.t(), DateTime.t()}) :: :ok | {:error, term()}
  def consume_keyless({replay_key, expires}) do
    case ReplayStore.consume(replay_key, expires) do
      {:error, %fault{}} when fault in @database_faults ->
        {:error, {503, "verification_unavailable", "could not verify replay state"}}

      other ->
        other
    end
  rescue
    _error in @database_faults ->
      {:error, {503, "verification_unavailable", "could not verify replay state"}}
  end

  @doc """
  Atomically consumes the single-use replay key and (for production sites) counts
  `subject` in the customer's current billing period.
  """
  @spec commit_keyed(Site.t(), Customer.t(), String.t(), {String.t(), DateTime.t()}) ::
          {:ok, map() | nil} | {:error, term()}
  def commit_keyed(site, customer, subject, kept) do
    case record(site, customer, subject, kept) do
      {:ok, %{period: period} = counted} ->
        Billing.remember_counted(period, subject)
        {:ok, counted}

      {:error, %fault{} = error} when fault in @database_faults ->
        unrecorded(site, error)

      recorded ->
        recorded
    end
  rescue
    error in @database_faults -> unrecorded(site, error)
  end

  defp record(%Site{environment: :sandbox}, _customer, _subject, {replay_key, expires}) do
    with :ok <- ReplayStore.consume(replay_key, expires), do: {:ok, nil}
  end

  defp record(%Site{environment: :production} = site, customer, subject, {replay_key, expires}) do
    Repo.transact(fn ->
      with :ok <- ReplayStore.consume(replay_key, expires),
           {:ok, period} <- Billing.period_to_count(customer),
           {:ok, new?} <- Billing.count_agent(period, site, subject) do
        {:ok, %{period: period, new?: new?}}
      end
    end)
  end

  defp unrecorded(site, error) do
    Logger.error("keyed check not recorded site=#{site.id} error=#{inspect(error.__struct__)}")

    {:error,
     {503, "verification_unavailable",
      "the check could not be recorded just now; send the request again, signed fresh"}}
  end
end
