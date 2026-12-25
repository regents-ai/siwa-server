defmodule SiwaServerWeb.ActivityController do
  @moduledoc """
  Lets a Regents site read how much one wallet's agent was verified at each site
  on each of the last 30 days, so a person can see where their agent has been
  active. The answer also names the agent registry listing the wallet
  registered through this server or linked last, so the site can link to it, and the
  World ID-verified person AgentBook last named behind it, if any.
  Each site reads with its own key. Every read is counted under the site whose
  key it presented, or under "missing_key" (absent or blank authorization
  header) or "invalid_key" (non-empty key matching no configured site), so
  unauthenticated probes and misconfigured site keys show up separately in the
  metrics.
  """

  use SiwaServerWeb, :controller

  require Logger

  alias SiwaServer.{AgentBook, AgentRegistration, Config}
  alias SiwaServer.Siwa.ActivityStore
  alias SiwaServerWeb.FallbackController
  alias SiwaServerWeb.Plugs.ScannerTarpit

  action_fallback SiwaServerWeb.FallbackController

  @address ~r/\A0x[0-9a-fA-F]{40}\z/

  def read(conn, params) do
    case Config.authorize_activity_reader(get_req_header(conn, "authorization")) do
      {:ok, reader} ->
        counted(reader)
        read_authorized(conn, reader, params)

      {:error, :missing_key} ->
        counted("missing_key")
        Logger.warning("activity read refused: missing authorization header")

        conn
        |> ScannerTarpit.mark_missing_key()
        |> FallbackController.call(unauthorized())

      {:error, :invalid_key} ->
        counted("invalid_key")
        Logger.warning("activity read refused: invalid site key presented")
        unauthorized()
    end
  end

  defp read_authorized(conn, reader, params) do
    case cast(params) do
      {:ok, wallet_address, since} ->
        Logger.info("activity read reader=#{reader} wallet=#{String.downcase(wallet_address)}")

        json(conn, %{
          data: %{
            days: wallet_address |> ActivityStore.days(since) |> Enum.map(&day/1),
            agentRegistration: AgentRegistration.latest(wallet_address),
            agentBook: AgentBook.human(wallet_address)
          }
        })

      {:error, _reason} = error ->
        error
    end
  end

  defp counted(reader),
    do: :telemetry.execute([:siwa_server, :siwa, :activity, :read], %{}, %{reader: reader})

  defp cast(%{"wallet_address" => wallet_address, "since" => since} = params)
       when is_binary(wallet_address) and is_binary(since) do
    with [] <- Map.keys(params) -- ["wallet_address", "since"],
         true <- Regex.match?(@address, wallet_address),
         {:ok, since, _offset} <- DateTime.from_iso8601(since) do
      {:ok, wallet_address, since}
    else
      _invalid -> invalid()
    end
  end

  defp cast(_params), do: invalid()

  defp day(line) do
    %{
      line
      | day: Date.to_iso8601(line.day),
        first_seen_at: DateTime.to_iso8601(line.first_seen_at),
        last_seen_at: DateTime.to_iso8601(line.last_seen_at)
    }
  end

  defp unauthorized,
    do: {:error, {401, "activity_read_unauthorized", "invalid activity read token"}}

  defp invalid,
    do:
      {:error,
       {400, "invalid_activity_request", "wallet_address and an ISO 8601 since are required"}}
end
