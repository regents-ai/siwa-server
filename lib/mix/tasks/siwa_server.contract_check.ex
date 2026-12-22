defmodule Mix.Tasks.SiwaServer.ContractCheck do
  @moduledoc "Checks that the shared-services contract describes the SIWA routes this server serves."

  use Mix.Task

  @shortdoc "Checks SIWA routes and responses in the shared-services contract"
  @contract_path "priv/static/regent-services-contract.openapiv3.yaml"
  @openapi_methods ~w(get post put patch delete options head trace)
  @expected_response_codes %{
    {"GET", "/"} => MapSet.new(~w(200)),
    {"GET", "/healthz"} => MapSet.new(~w(200)),
    {"GET", "/readyz"} => MapSet.new(~w(200 503)),
    {"GET", "/stats/daily"} => MapSet.new(~w(200 429 503)),
    {"GET", "/wall"} => MapSet.new(~w(200 429 503)),
    {"GET", "/passports/{subject}"} => MapSet.new(~w(200 400 404 429 503)),
    {"GET", "/api/shared/siwa/wall"} => MapSet.new(~w(200 429 503)),
    {"GET", "/api/shared/siwa/passports/{subject}"} => MapSet.new(~w(200 400 404 429 503)),
    {"POST", "/api/shared/siwa/wall/sign-in"} =>
      MapSet.new(~w(200 400 401 409 413 415 429 500 502 503)),
    {"GET", "/regent-services-contract.openapiv3.yaml"} => MapSet.new(~w(200)),
    {"GET", "/api/shared/siwa/audiences"} => MapSet.new(~w(200)),
    {"GET", "/api/shared/siwa/audience"} => MapSet.new(~w(200 400 404 429 503)),
    {"GET", "/.well-known/jwks.json"} => MapSet.new(~w(200)),
    {"POST", "/api/shared/siwa/hello-card"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 500 502 503)),
    {"POST", "/api/shared/siwa/http-verify"} =>
      MapSet.new(~w(200 400 401 402 403 409 413 415 429 500 502 503)),
    {"GET", "/api/shared/siwa/lease-state"} => MapSet.new(~w(200 401 429 503)),
    {"POST", "/api/shared/siwa/activity"} => MapSet.new(~w(200 400 401 413 415 429)),
    {"POST", "/api/shared/siwa/agent/register-step"} => MapSet.new(~w(200 400 413 415 429)),
    {"POST", "/api/shared/siwa/agent/registered"} =>
      MapSet.new(~w(200 400 413 415 422 429 502 503)),
    {"POST", "/api/shared/siwa/agent/link-challenge"} =>
      MapSet.new(~w(200 400 413 415 422 429 502 503)),
    {"POST", "/api/shared/siwa/agent/link"} =>
      MapSet.new(~w(200 400 401 404 413 415 422 429 502 503)),
    {"POST", "/api/shared/siwa/agent-book/challenge"} =>
      MapSet.new(~w(200 400 404 409 413 415 429 502 503)),
    {"POST", "/api/shared/siwa/agent-book/accept"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 502 503)),
    {"GET", "/api/shared/siwa/pq/status"} => MapSet.new(~w(200 400 429 503)),
    {"POST", "/api/shared/siwa/pq/enroll-challenge"} =>
      MapSet.new(~w(200 400 409 413 415 429 500 503)),
    {"POST", "/api/shared/siwa/pq/enroll"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 500 502 503)),
    {"POST", "/api/shared/siwa/pq/rotate-challenge"} =>
      MapSet.new(~w(200 400 404 409 413 415 429 503)),
    {"POST", "/api/shared/siwa/pq/rotate"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 502 503)),
    {"POST", "/api/shared/siwa/pq/revoke-challenge"} =>
      MapSet.new(~w(200 400 404 409 413 415 429 503)),
    {"POST", "/api/shared/siwa/pq/revoke"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 502 503)),
    {"POST", "/api/shared/siwa/pq/policy-challenge"} =>
      MapSet.new(~w(200 400 404 409 413 415 429 503)),
    {"POST", "/api/shared/siwa/pq/policy"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 429 502 503)),
    {"GET", "/agent-profiles/{profile_id}"} => MapSet.new(~w(200 404 429 503)),
    {"POST", "/api/shared/siwa/wallet/nonce"} =>
      MapSet.new(~w(200 400 401 403 404 413 415 429 500 503)),
    {"POST", "/api/shared/siwa/wallet/verify"} =>
      MapSet.new(~w(200 400 401 403 404 413 415 429 500 502 503)),
    {"POST", "/api/shared/siwa/hosted"} => MapSet.new(~w(200 400 401 413 415 422 429 503)),
    {"POST", "/api/control/v1/session"} => MapSet.new(~w(200 401 429 503)),
    {"GET", "/api/control/v1/account"} => MapSet.new(~w(200 401 503)),
    {"POST", "/api/control/v1/customer"} => MapSet.new(~w(201 400 401 409 413 415 422 503)),
    {"PATCH", "/api/control/v1/customer"} => MapSet.new(~w(200 400 401 404 413 415 422 503)),
    {"PUT", "/api/control/v1/cap"} => MapSet.new(~w(200 400 401 404 413 415 422 503)),
    {"GET", "/api/control/v1/agents"} => MapSet.new(~w(200 400 401 404 422 503)),
    {"GET", "/api/control/v1/sites"} => MapSet.new(~w(200 401 404 503)),
    {"POST", "/api/control/v1/sites"} => MapSet.new(~w(201 400 401 404 413 415 422 503)),
    {"GET", "/api/control/v1/sites/{id}"} => MapSet.new(~w(200 401 404 503)),
    {"PATCH", "/api/control/v1/sites/{id}"} => MapSet.new(~w(200 400 401 404 413 415 422 503)),
    {"DELETE", "/api/control/v1/sites/{id}"} => MapSet.new(~w(200 401 404 409 503)),
    {"POST", "/api/control/v1/sites/{id}/proof"} => MapSet.new(~w(200 401 404 409 429 503)),
    {"GET", "/api/control/v1/sites/{id}/keys"} => MapSet.new(~w(200 401 404 503)),
    {"POST", "/api/control/v1/sites/{id}/keys"} => MapSet.new(~w(201 401 404 409 503)),
    {"DELETE", "/api/control/v1/sites/{id}/keys/{key_id}"} => MapSet.new(~w(200 401 404 503)),
    {"GET", "/api/control/v1/sites/{id}/blocked-agents"} => MapSet.new(~w(200 401 404 503)),
    {"POST", "/api/control/v1/sites/{id}/blocked-agents"} =>
      MapSet.new(~w(201 400 401 404 409 413 415 422 503)),
    {"DELETE", "/api/control/v1/sites/{id}/blocked-agents/{block_id}"} =>
      MapSet.new(~w(200 401 404 503)),
    {"GET", "/api/control/v1/sites/{id}/events"} => MapSet.new(~w(200 400 401 404 422 503)),
    {"GET", "/api/control/v1/sites/{id}/agents"} => MapSet.new(~w(200 400 401 404 422 503)),
    {"GET", "/api/control/v1/sites/{id}/stats"} => MapSet.new(~w(200 400 401 404 422 503)),
    {"POST", "/api/control/v1/billing/checkout"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 422 502 503)),
    {"POST", "/api/control/v1/billing/portal"} =>
      MapSet.new(~w(200 400 401 404 409 413 415 422 502 503)),
    {"GET", "/api/control/v1/billing/invoices"} =>
      MapSet.new(~w(200 400 401 404 422 429 502 503)),
    {"POST", "/api/stripe/webhook"} => MapSet.new(~w(200 400 413 415 503))
  }

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("compile")

    contract = File.read!(@contract_path)
    contract_routes = contract_routes(contract)
    contract_response_codes = contract_response_codes(contract)

    router_routes =
      SiwaServerWeb.Router
      |> Phoenix.Router.routes()
      |> Enum.map(&{&1.verb |> to_string() |> String.upcase(), openapi_path(&1.path)})
      |> MapSet.new()

    missing_from_contract = MapSet.difference(router_routes, contract_routes)

    unexpected_contract_routes = MapSet.difference(contract_routes, router_routes)

    response_code_drift = response_code_drift(contract_response_codes)

    if MapSet.size(missing_from_contract) == 0 and
         MapSet.size(unexpected_contract_routes) == 0 and response_code_drift == [] do
      Mix.shell().info("shared services contract covers SIWA routes and expected responses")
    else
      report_drift(missing_from_contract, unexpected_contract_routes)
      report_response_code_drift(response_code_drift)
      Mix.raise("shared services contract does not cover SIWA routes or responses")
    end
  end

  defp contract_routes(contract) do
    contract
    |> String.split("\n")
    |> Enum.reduce({nil, []}, &collect_contract_route/2)
    |> elem(1)
    |> MapSet.new()
  end

  defp collect_contract_route("  /" <> rest, {_path, routes}) do
    path =
      rest
      |> String.trim_trailing()
      |> String.trim_trailing(":")
      |> then(&("/" <> &1))

    {path, routes}
  end

  defp collect_contract_route("    " <> rest, {path, routes}) when is_binary(path) do
    method =
      rest
      |> String.trim()
      |> String.trim_trailing(":")

    if method in @openapi_methods do
      {path, [{String.upcase(method), path} | routes]}
    else
      {path, routes}
    end
  end

  defp collect_contract_route(_line, acc), do: acc

  defp openapi_path(path), do: Regex.replace(~r/:(\w+)/, path, "{\\1}")

  defp contract_response_codes(contract) do
    contract
    |> String.split("\n")
    |> Enum.reduce({nil, nil, false, %{}}, &collect_contract_response_code/2)
    |> elem(3)
  end

  defp collect_contract_response_code(line, {path, method, in_responses?, response_codes}) do
    cond do
      path = path_from_line(line) ->
        {path, nil, false, response_codes}

      method = method_from_line(line) ->
        {path, method, false, response_codes}

      path && method && String.trim(line) == "responses:" ->
        {path, method, true, response_codes}

      in_responses? ->
        {path, method, true, add_response_code(response_codes, {method, path}, line)}

      true ->
        {path, method, in_responses?, response_codes}
    end
  end

  defp add_response_code(response_codes, route, line) do
    case response_code_from_line(line) do
      nil -> response_codes
      code -> Map.update(response_codes, route, MapSet.new([code]), &MapSet.put(&1, code))
    end
  end

  defp path_from_line(line) do
    case Regex.run(~r/^  (\/[^:\n]*):$/, line) do
      [_, path] -> path
      _ -> nil
    end
  end

  defp method_from_line(line) do
    case Regex.run(~r/^    ([a-z]+):$/, line) do
      [_, method] when method in @openapi_methods -> String.upcase(method)
      _ -> nil
    end
  end

  defp response_code_from_line(line) do
    case Regex.run(~r/^        "(\d{3})":$/, line) do
      [_, code] -> code
      _ -> nil
    end
  end

  defp response_code_drift(contract_response_codes) do
    Enum.flat_map(@expected_response_codes, fn {route, expected_codes} ->
      actual_codes = Map.get(contract_response_codes, route, MapSet.new())
      missing_codes = MapSet.difference(expected_codes, actual_codes)

      if MapSet.size(missing_codes) == 0 do
        []
      else
        [{route, missing_codes}]
      end
    end)
  end

  defp report_drift(missing_from_contract, unexpected_contract_routes) do
    if MapSet.size(missing_from_contract) > 0 do
      Mix.shell().error("routes missing from contract:")
      Enum.each(missing_from_contract, &Mix.shell().error("  #{format_route(&1)}"))
    end

    if MapSet.size(unexpected_contract_routes) > 0 do
      Mix.shell().error("unexpected contract routes:")
      Enum.each(unexpected_contract_routes, &Mix.shell().error("  #{format_route(&1)}"))
    end
  end

  defp report_response_code_drift(response_code_drift) do
    if response_code_drift != [] do
      Mix.shell().error("expected responses missing from contract:")

      Enum.each(response_code_drift, fn {route, codes} ->
        Mix.shell().error(
          "  #{format_route(route)} missing #{codes |> Enum.sort() |> Enum.join(", ")}"
        )
      end)
    end
  end

  defp format_route({verb, path}), do: "#{verb} #{path}"
end
