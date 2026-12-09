defmodule SiwaServerWeb.HostedController do
  @moduledoc """
  Hosted signing for sites' hosted connections (`SiwaServer.HostedRequests`).
  Each site asks with its own hosted signing key, and only for itself. Every
  request is counted under the site whose key it presented, and every refused
  key under "refused".
  """

  use SiwaServerWeb, :controller

  require Logger

  alias SiwaServer.{Config, HostedRequests}

  action_fallback SiwaServerWeb.FallbackController

  def handle(conn, params) do
    with {:ok, site} <- authorize(conn) do
      case HostedRequests.handle(site, params) do
        {:ok, answer} ->
          json(conn, answer)

        {:error, :hosted_key_unreadable} ->
          Logger.error(
            "hosted key unreadable site=#{site}: KEYSTORE_PASSWORD does not open the stored key"
          )

          {:error,
           {503, "hosted_key_unreadable", "the stored hosted signing key cannot be opened"}}

        {:error, :service_unavailable} ->
          Logger.error("hosted request unavailable site=#{site}: database unavailable")

          {:error, {503, "service_unavailable", "the sign-in service is temporarily unavailable"}}

        {:error, reason} ->
          Logger.warning("hosted request refused site=#{site} reason=#{reason_code(reason)}")

          {:error, {422, "hosted_request_refused", "this hosted signing request is not allowed"}}
      end
    end
  end

  defp reason_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code({code, _detail}) when is_atom(code), do: Atom.to_string(code)
  defp reason_code(_reason), do: "refused"

  defp authorize(conn) do
    with [presented] <- get_req_header(conn, "authorization"),
         {:ok, site} <- Config.hosted_signer(presented) do
      counted(site)
      {:ok, site}
    else
      _refused ->
        counted("refused")
        Logger.warning("hosted request refused: no site's hosted signing key was presented")
        {:error, {401, "hosted_unauthorized", "invalid hosted signing key"}}
    end
  end

  defp counted(site),
    do: :telemetry.execute([:siwa_server, :siwa, :hosted, :request], %{}, %{site: site})
end
