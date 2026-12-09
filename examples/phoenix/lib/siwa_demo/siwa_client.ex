defmodule SiwaDemo.SiwaClient do
  @moduledoc """
  Asks the SIWA service whether one signed agent request is good, with this site's
  server key.

  A redirect is not followed, so the key goes only to the service. On 4xx/5xx
  refusals, preserves any `Retry-After` header so `SiwaDemoWeb.AgentAuth` can
  pass it on when answering `503`.
  """

  @behaviour Siwa.AgentAuthPlug.Client

  @impl true
  def verify_http_request(payload, opts) do
    case Req.post(
           Application.fetch_env!(:siwa_demo, :siwa_service) <>
             Siwa.AgentAuthPlug.http_verify_path(),
           json: payload,
           auth: {:bearer, Application.fetch_env!(:siwa_demo, :siwa_server_key)},
           headers: [{"x-siwa-audience", Keyword.fetch!(opts, :audience)}],
           redirect: false
         ) do
      {:ok, %{status: status, body: body, headers: headers}} when status in 400..599 ->
        {:error, deny_meta(status, body, headers)}

      other ->
        other
    end
  end

  defp deny_meta(status, body, headers) do
    meta =
      %{reason: :"siwa_http_#{status}", source: :siwa_http, siwa_status: status}
      |> put_retry_after(headers)

    case body do
      %{"error" => %{} = error} ->
        Enum.reduce(
          [siwa_code: "code", siwa_message: "message", siwa_hint: "hint"],
          meta,
          fn {key, field}, acc ->
            case error do
              %{^field => value} when is_binary(value) and value != "" ->
                Map.put(acc, key, value)

              _other ->
                acc
            end
          end
        )

      _other ->
        meta
    end
  end

  defp put_retry_after(meta, headers) when is_map(headers) do
    case Map.get(headers, "retry-after") do
      [value | _rest] when is_binary(value) and value != "" ->
        Map.put(meta, :retry_after, value)

      value when is_binary(value) and value != "" ->
        Map.put(meta, :retry_after, value)

      _none ->
        meta
    end
  end

  defp put_retry_after(meta, _headers), do: meta
end
