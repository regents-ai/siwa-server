defmodule SiwaServerWeb.HostedController do
  @moduledoc """
  Hosted signing for sites' hosted connections (`SiwaServer.HostedRequests`).
  Each site asks with its own hosted signing key, and only for itself. Every
  request is counted under the site whose key it presented, or under
  "missing_key" (absent or blank authorization header) or "invalid_key"
  (non-empty key matching no configured site).
  """

  use SiwaServerWeb, :controller

  require Logger

  alias SiwaServer.{Config, HostedRequests}
  alias SiwaServerWeb.FallbackController
  alias SiwaServerWeb.Plugs.ScannerTarpit

  action_fallback SiwaServerWeb.FallbackController

  def handle(conn, params) do
    case Config.authorize_hosted_signer(get_req_header(conn, "authorization")) do
      {:ok, site} ->
        counted(site)
        handle_authorized(conn, site, params)

      {:error, :missing_key} ->
        counted("missing_key")
        Logger.warning("hosted request refused: missing authorization header")

        conn
        |> ScannerTarpit.mark_missing_key()
        |> FallbackController.call(unauthorized())

      {:error, :invalid_key} ->
        counted("invalid_key")
        Logger.warning("hosted request refused: invalid hosted signing key presented")
        unauthorized()
    end
  end

  defp handle_authorized(conn, site, params) do
    case HostedRequests.handle(site, params) do
      {:ok, answer} ->
        json(conn, answer)

      {:error, :hosted_key_unreadable} ->
        Logger.error(
          "hosted key unreadable site=#{site}: KEYSTORE_PASSWORD does not open the stored key"
        )

        {:error, {503, "hosted_key_unreadable", "the stored hosted signing key cannot be opened"}}

      {:error, :service_unavailable} ->
        Logger.error("hosted request unavailable site=#{site}: database unavailable")

        {:error, {503, "service_unavailable", "the sign-in service is temporarily unavailable"}}

      {:error, reason} ->
        Logger.warning("hosted request refused site=#{site} reason=#{reason_code(reason)}")

        {:error, {422, "hosted_request_refused", "this hosted signing request is not allowed"}}
    end
  end

  defp reason_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code({code, _detail}) when is_atom(code), do: Atom.to_string(code)
  defp reason_code(_reason), do: "refused"

  defp unauthorized,
    do: {:error, {401, "hosted_unauthorized", "invalid hosted signing key"}}

  defp counted(site),
    do: :telemetry.execute([:siwa_server, :siwa, :hosted, :request], %{}, %{site: site})
end
