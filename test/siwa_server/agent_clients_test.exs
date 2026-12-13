defmodule SiwaServer.AgentClientsTest do
  use ExUnit.Case, async: true

  @moduletag tmp_dir: "Team files – Montréal"
  @clients [{"python3", "siwa_agent.py"}, {"node", "siwa-agent.mjs"}]

  test "help distinguishes first enrollment from rotation", %{tmp_dir: home} do
    for client <- @clients do
      assert {help, 0} = run_client(client, home, ["--help"])
      assert help =~ "Post-quantum keys:"
      assert help =~ ~r/pq-enroll .*first .* key/
      assert help =~ "--force cannot replace an enrolled key"
      assert help =~ ~r/pq-rotate .*--keep-previous.*enrolled pq_key\.json/
      assert help =~ "revokes the previous key by default"
    end

    assert {js_help, 0} = run_client({"node", "siwa-agent.mjs"}, home, ["--help"])
    assert js_help =~ "Node 25+ for native ML-DSA-65"
    assert js_help =~ "optional @noble/post-quantum fallback is unverified"
    assert js_help =~ "does not verify local ML-DSA-65 signing"

    js_source = File.read!(Path.expand("../../priv/static/agent/siwa-agent.mjs", __DIR__))

    assert js_source =~
             "ML-DSA-65 requires Node 25+ (built-in); the optional `@noble/post-quantum` (`@noble/post-quantum/ml-dsa`) fallback is unpinned and unverified"

    refute js_source =~ "npm install @noble/post-quantum"
  end

  test "missing and incomplete files give distinct recovery advice", %{tmp_dir: home} do
    # Only matching labels, with no key material or signer.
    File.write!(Path.join(home, "key.json"), ~s({"address":"example","chain_id":1}))
    path = Path.join(home, "pq_key.json")

    for client <- @clients,
        args <- [["pq-rotate"], ["pq-revoke", "--pq-key-id", "example"], ["pq-upgrade"]] do
      message = client_error(client, home, args)
      assert message =~ "For first enrollment, run pq-enroll"
      assert message =~ "If already enrolled, restore"
      assert String.ends_with?(message, path)
    end

    File.write!(path, ~s({"wallet_address":"example","chain_id":1}))

    for client <- @clients do
      message = client_error(client, home, ["pq-rotate"])
      assert message =~ "pq-rotate"
      assert message =~ "first restore"
      refute message =~ "pq-enroll"
      assert String.ends_with?(message, path)
    end
  end

  defp client_error(client, home, args) do
    assert {output, 2} = run_client(client, home, args)
    %{"error" => message} = JSON.decode!(output)
    message
  end

  defp run_client({runtime, file}, home, args) do
    script = Path.expand("../../priv/static/agent/#{file}", __DIR__)

    System.cmd(runtime, [script | args],
      env: [{"SIWA_AGENT_HOME", home}, {"SIWA_BROKER", "offline:"}],
      stderr_to_stdout: true
    )
  end
end
