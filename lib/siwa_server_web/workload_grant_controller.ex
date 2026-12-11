defmodule SiwaServerWeb.WorkloadGrantController do
  @moduledoc """
  Workload Authorization Grants (`SiwaServer.WorkloadGrant`), the key set they
  are checked with and each agent's issuer metadata.

  `POST /api/shared/siwa/workload-grant` is the agent's own signed request to
  this server, checked as a hello card request is
  (`SiwaServerWeb.HelloCardController.signed_request/1`), with the sign-in
  receipt the agent holds for any Regent site in `SIWA_WALLET_ORIGINS`. Its
  body is exactly `audience`, the receiving authorization server's issuer (an
  `https://` URL with a host and no fragment, at most 255 bytes), and
  optionally `audTenant` (1 to 255 bytes) and `scope` (1 to 1000 bytes of
  RFC 6749 scope tokens separated by single spaces). While `SIWA_GRANT_KEYS`
  is unset it is refused with 503 before anything else.
  """

  use SiwaServerWeb, :controller

  alias SiwaServer.Siwa.HttpVerifier
  alias SiwaServer.WorkloadGrant
  alias SiwaServerWeb.HelloCardController

  action_fallback SiwaServerWeb.FallbackController

  @fields ~w(audience audTenant scope)
  # RFC 6749 section 3.3: scope-token *( SP scope-token ).
  @scope_regex ~r/\A[\x21\x23-\x5B\x5D-\x7E]+(?: [\x21\x23-\x5B\x5D-\x7E]+)*\z/
  @published "public, max-age=300"

  def jwks(conn, _params) do
    conn
    |> put_resp_header("cache-control", @published)
    |> json(WorkloadGrant.jwks())
  end

  def metadata(conn, %{"chain" => chain, "address" => address}) do
    with {:ok, metadata} <- WorkloadGrant.metadata(chain, address) do
      conn
      |> put_resp_header("cache-control", @published)
      |> json(metadata)
    end
  end

  def create(conn, _params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with :ok <- WorkloadGrant.configured(),
         {:ok, asked} <- asked(conn.body_params),
         {:ok, request} <- HelloCardController.signed_request(conn),
         {:ok, audience} <- receipt_audience(request),
         {:ok, subject} <- HttpVerifier.verify_own(request, audience) do
      json(conn, %{"code" => "workload_grant", "data" => WorkloadGrant.issue(subject, asked)})
    end
  end

  # The claims the body asks for, under their claim names.
  defp asked(body) do
    with [] <- Map.keys(body) -- @fields,
         true <- audience?(body["audience"]),
         true <- optional?(body, "audTenant", &(byte_size(&1) in 1..255)),
         true <- optional?(body, "scope", &(byte_size(&1) <= 1000 and scope?(&1))) do
      {:ok,
       %{"aud" => body["audience"], "aud_tenant" => body["audTenant"], "scope" => body["scope"]}
       |> Map.reject(fn {_claim, value} -> is_nil(value) end)}
    else
      _invalid ->
        {:error,
         {400, "invalid_request",
          "the body must be {\"audience\": \"<https issuer>\"} with optional audTenant and scope, and nothing else"}}
    end
  end

  defp audience?(audience) when is_binary(audience) and byte_size(audience) <= 255 do
    match?(
      {:ok, %URI{scheme: "https", host: <<_, _::binary>>, fragment: nil}},
      URI.new(audience)
    )
  end

  defp audience?(_audience), do: false

  defp optional?(body, field, valid?) do
    case Map.fetch(body, field) do
      :error -> true
      {:ok, value} when is_binary(value) -> valid?.(value)
      {:ok, _value} -> false
    end
  end

  defp scope?(scope), do: Regex.match?(@scope_regex, scope)

  # The Regent audience the agent's receipt was issued for, read only to name it
  # to `HttpVerifier.verify_own/2`, which checks the receipt, that audience and
  # the signed request.
  defp receipt_audience(%{headers: headers}) do
    with {:ok, receipt} <- Map.fetch(headers, Siwa.Contract.header_for("receipt")),
         [payload | _mac] <- String.split(receipt, ".", parts: 2),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"aud" => audience}} when is_binary(audience) <- Jason.decode(json) do
      {:ok, audience}
    else
      :error -> {:error, Siwa.Contract.refusal(:missing_signed_headers)}
      _malformed -> {:error, Siwa.Contract.refusal(:invalid_receipt)}
    end
  end
end
