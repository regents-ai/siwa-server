defmodule SiwaServerWeb.AgentSiwaController do
  use SiwaServerWeb, :controller

  alias SiwaServer.Siwa.HttpVerifier

  action_fallback SiwaServerWeb.FallbackController

  # A site that sends `Authorization` asks with its server key; one that does
  # not, with its audience alone (`SiwaServer.Siwa.HttpVerifier`).
  def http_verify(conn, params) do
    with {:ok, payload} <- verify(conn, params), do: json(conn, payload)
  end

  # Authenticated with the site's `Authorization: Bearer siwa_sk_*` server key:
  # returns the site's current policy flags, active origins, deterministic
  # `policyVersion`, and denylist (`blockedSubjects`, `blockedHumans`) so
  # local cryptographically-verified 60s read-lease SDKs stay fail-closed.
  def lease_state(conn, _params) do
    with {:ok, payload} <- lease_state_with_authorization(get_req_header(conn, "authorization")),
         do: json(conn, payload)
  end

  defp lease_state_with_authorization([authorization]),
    do: HttpVerifier.lease_state_for_key(bearer(authorization))

  defp lease_state_with_authorization([]),
    do: {:error, {401, "site_key_invalid", "a site server key is required"}}

  defp lease_state_with_authorization(_duplicate),
    do: {:error, {401, "site_key_invalid", "duplicate authorization header"}}

  defp verify(conn, params) do
    with {:ok, audience} <- named_audience(conn) do
      verify_with_authorization(get_req_header(conn, "authorization"), params, audience)
    end
  end

  defp verify_with_authorization([], _params, nil),
    do: {:error, {401, "receipt_audience_required", "request audience is required"}}

  defp verify_with_authorization([], params, audience), do: HttpVerifier.verify(params, audience)

  defp verify_with_authorization([authorization], params, audience),
    do: HttpVerifier.verify_for_key(params, bearer(authorization), audience)

  defp verify_with_authorization(_duplicate, _params, _audience),
    do: {:error, {401, "site_key_invalid", "duplicate authorization header"}}

  # Anything but a bearer is no key, and is refused as one that matches no site.
  defp bearer("Bearer " <> key), do: String.trim(key)
  defp bearer(_not_a_bearer), do: ""

  defp named_audience(conn) do
    case get_req_header(conn, "x-siwa-audience") do
      [] ->
        {:ok, nil}

      [value] ->
        case String.trim(value) do
          "" -> {:ok, nil}
          audience -> {:ok, audience}
        end

      _duplicate ->
        {:error, {400, "invalid_request", "duplicate x-siwa-audience header"}}
    end
  end
end
