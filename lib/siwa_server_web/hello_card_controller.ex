defmodule SiwaServerWeb.HelloCardController do
  @moduledoc """
  Hello cards (`SiwaServer.HelloCard`) and the keys they are checked with.

  `POST /api/shared/siwa/hello-card` is the agent's own signed request to this
  server, its body exactly `{"pairedOn": "<audience>"}`. While `SIWA_CARD_KEYS`
  is unset it is refused with 503 before anything else; otherwise an audience
  `SIWA_WALLET_ORIGINS` does not name is refused with 404, and the request is
  checked the way `Siwa.AgentAuthPlug` hands a request to the sign-in server:
  its method, path with query, the host it reached, the signed headers in lower
  case, and the digest of the body bytes as received (`SiwaServerWeb.RawBody`).
  """

  use SiwaServerWeb, :controller

  alias SiwaServer.{Config, HelloCard}
  alias SiwaServer.Siwa.HttpVerifier

  action_fallback SiwaServerWeb.FallbackController

  def jwks(conn, _params) do
    conn
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> json(HelloCard.jwks())
  end

  def create(conn, _params) do
    with :ok <- HelloCard.configured(),
         {:ok, paired_on} <- paired_on(conn.body_params),
         {:ok, request} <- signed_request(conn),
         {:ok, subject} <- HttpVerifier.verify_own(request, paired_on),
         {:ok, card} <- HelloCard.issue(subject, paired_on) do
      json(conn, %{"code" => "hello_card", "data" => card})
    end
  end

  defp paired_on(%{"pairedOn" => audience} = body)
       when is_binary(audience) and map_size(body) == 1 do
    if Map.has_key?(Config.wallet_origins(), audience),
      do: {:ok, audience},
      else:
        {:error,
         {404, "hello_card_site_unknown", "no Regent site takes hello cards by that name"}}
  end

  defp paired_on(_body),
    do:
      {:error,
       {400, "invalid_request", "the body must be {\"pairedOn\": \"<site>\"} and nothing else"}}

  @doc """
  An agent's own signed request to this server, from the connection, as
  `HttpVerifier.verify_own/2` takes it; also used for workload grants
  (`SiwaServerWeb.WorkloadGrantController`).
  """
  @spec signed_request(Plug.Conn.t()) ::
          {:ok, map()} | {:error, {400, String.t(), String.t()}}
  def signed_request(conn) do
    forwarded = Siwa.ContractV3.forwarded_headers()

    with {:ok, headers} <- unique_forwarded_headers(conn.req_headers, forwarded) do
      {:ok,
       %{
         method: conn.method,
         path: path(conn),
         authority: Siwa.Contract.authority(conn),
         headers: headers,
         body_digest:
           Siwa.RequestAuth.content_digest_for_body(Map.get(conn.private, :raw_body, ""))
       }}
    end
  end

  defp unique_forwarded_headers(req_headers, forwarded) do
    Enum.reduce_while(req_headers, {:ok, %{}}, fn {name, value}, {:ok, acc} ->
      key = String.downcase(name)

      cond do
        key not in forwarded ->
          {:cont, {:ok, acc}}

        Map.has_key?(acc, key) ->
          {:halt, {:error, {400, "invalid_request", "duplicate signed request header: #{key}"}}}

        true ->
          {:cont, {:ok, Map.put(acc, key, value)}}
      end
    end)
  end

  defp path(%Plug.Conn{request_path: path, query_string: ""}), do: path
  defp path(%Plug.Conn{request_path: path, query_string: query}), do: path <> "?" <> query
end
