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

  test "passkey.js reuses created credentialId across 2-step Touch ID retry and guards bad mode/hex" do
    passkey_path = Path.expand("../../assets/agent/passkey.js", __DIR__)
    passkey_source = File.read!(passkey_path)

    # build_agent_page.py forbids escaping chars in standalone client literals.
    for forbidden <- [~s("""), "`", "${", "\\"] do
      refute String.contains?(passkey_source, forbidden)
    end

    harness = """
    const fs = require("fs");
    const vm = require("vm");
    const src = fs.readFileSync(#{JSON.encode!(passkey_path)}, "utf8");

    function runScenario(setup, credsImpl) {
      const elements = {};
      const makeEl = (id) => ({
        id,
        textContent: "",
        disabled: false,
        hidden: false,
        attrs: {},
        onclick: null,
        setAttribute(k, v) { this.attrs[k] = v; },
        removeAttribute(k) { delete this.attrs[k]; },
        focus() {},
      });
      for (const id of ["title", "lead", "lead-done", "opener", "address", "copy", "message", "go", "note", "done", "share"]) {
        elements[id] = makeEl(id);
      }
      const posted = [];
      const sandbox = {
        document: { title: "", getElementById: (id) => elements[id] },
        navigator: { credentials: credsImpl, clipboard: { writeText: async () => {} } },
        crypto: {
          getRandomValues: (arr) => arr.fill(7),
          subtle: { digest: async () => new Uint8Array(32).buffer },
        },
        TextEncoder,
        Uint8Array,
        location: { pathname: "/confirm" },
        fetch: async (_p, opts) => { posted.push(JSON.parse(opts.body)); return { ok: true }; },
        console: { error() {} },
      };
      vm.runInNewContext(src.replace("__SETUP__", JSON.stringify(setup)), sandbox);
      return { elements, posted };
    }

    (async () => {
      // 1. Two-step Touch ID retry must NOT mint a second passkey.
      let creates = 0;
      let gets = 0;
      const seenAllowIds = [];
      const s1 = runScenario(
        { mode: "lock", opener: "test", address: "0x1111" },
        {
          async create() {
            creates += 1;
            return { rawId: new Uint8Array([0xaa, 0xbb]).buffer, getClientExtensionResults: () => ({}) };
          },
          async get(opts) {
            gets += 1;
            seenAllowIds.push(Buffer.from(opts.publicKey.allowCredentials[0].id).toString("hex"));
            if (gets === 1) {
              const err = new Error("user gesture expired");
              err.name = "NotAllowedError";
              throw err;
            }
            return { getClientExtensionResults: () => ({ prf: { results: { first: new Uint8Array([0x12, 0x34]).buffer } } }) };
          },
        }
      );
      await s1.elements.go.onclick();
      if (creates !== 1 || gets !== 1) throw new Error("expected 1 create and 1 get");
      if (s1.elements.go.textContent !== "Confirm Touch ID to finish") throw new Error("wrong retry button label");
      await s1.elements.go.onclick();
      if (creates !== 1 || gets !== 2) throw new Error("retry minted duplicate passkey");
      if (seenAllowIds[0] !== "aabb" || seenAllowIds[1] !== "aabb") throw new Error("wrong credential id reused");
      if (s1.posted.length !== 1 || s1.posted[0].credential_id !== "aabb" || s1.posted[0].secret !== "1234") {
        throw new Error("unexpected payload posted: " + JSON.stringify(s1.posted));
      }

      // 2. Unknown mode disables action cleanly without throwing.
      const s2 = runScenario({ mode: "bogus", opener: "test", address: "0x1111" }, {});
      if (!s2.elements.go.disabled || !s2.elements.note.textContent.includes("invalid")) {
        throw new Error("bad mode not handled cleanly");
      }

      // 3. Odd/empty credentialId shows friendly note instead of TypeError crash.
      const s3 = runScenario({ mode: "unlock", opener: "test", address: "0x1111", credentialId: "" }, { async get() {} });
      await s3.elements.go.onclick();
      if (!s3.elements.note.textContent.includes("incomplete")) {
        throw new Error("bad hex not caught cleanly: " + s3.elements.note.textContent);
      }
      console.log("PASSKEY_OK");
    })().catch((e) => { console.error(e); process.exit(1); });
    """

    assert {out, 0} = System.cmd("node", ["-e", harness], stderr_to_stdout: true)
    assert out =~ "PASSKEY_OK"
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
