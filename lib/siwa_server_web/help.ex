defmodule SiwaServerWeb.Help do
  @moduledoc """
  The next steps that come with every refusal, written for the agent that got
  it: shaped by the site it was trying to reach and by how it signs.

  The agent client says how it signs in the `x-agent-signer` header when it
  signs in: `own-key` when the client keeps the key, or the name of the agent's
  own signer command, such as `cast`. The header is advice only and is never
  trusted for anything else.
  """

  import Plug.Conn, only: [get_req_header: 2]

  alias SiwaServer.Config

  @guide "https://siwa.regents.sh/skill.md"
  @smart_wallet_chain "A smart wallet's signature holds only on the chain it lives on: if yours lives on Ethereum, run `use-wallet` again with `--chain ethereum --force`."
  @client "curl -fsSO https://siwa.regents.sh/agent/siwa_agent.py"

  @doc """
  What the agent should do next about a refusal with this code, for the site
  and signer `conn` names, as far as it names them.
  """
  @spec hint(String.t(), Plug.Conn.t()) :: String.t()
  def hint(code, conn) do
    context = %{
      audience: audience(conn),
      signer: signer(get_req_header(conn, "x-agent-signer")),
      path: conn.path_info
    }

    code |> steps(context) |> IO.iodata_to_binary()
  end

  defp audience(conn) do
    case {get_req_header(conn, "x-siwa-audience"), conn.body_params} do
      {[audience | _rest], _body} -> audience
      {[], %{"audience" => audience}} when is_binary(audience) -> audience
      _unnamed -> nil
    end
  end

  defp signer([value | _rest]) do
    value = value |> String.trim() |> String.downcase()
    if Regex.match?(~r/\A[a-z0-9][a-z0-9._-]{0,39}\z/, value), do: value
  end

  defp signer([]), do: nil

  defp steps(code, _context)
       when code in ~w(nonce_not_found nonce_expired nonce_already_used invalid_nonce message_invalid) do
    [
      "Sign-in challenges work once and last five minutes. Run the command again; ",
      "the client asks for a fresh challenge and signs it straight away."
    ]
  end

  defp steps("signature_invalid", context) do
    ["The signature does not come from the address you gave. ", signing(context.signer)]
  end

  defp steps("not_in_agent_book", _context) do
    [
      "World's AgentBook lists no person behind this wallet yet. Your person registers it with ",
      "`npx @worldcoin/agentkit-cli register <your address>`; once that lands on World Chain, ",
      "run `accept-world-id` again."
    ]
  end

  defp steps("agent_book_changed", _context) do
    [
      "World's AgentBook now names a different person behind this wallet than the challenge did. ",
      "Ask your person whether that is their number before you run `accept-world-id` again: ",
      "anyone with a World ID can put their number on any wallet."
    ]
  end

  defp steps("agent_book_already_accepted", _context) do
    [
      "This wallet has already accepted its World ID person, and that is for good: sites show ",
      "that person behind it whatever AgentBook names later. Nothing more to do."
    ]
  end

  defp steps(code, context) when code in ~w(receipt_invalid receipt_binding_mismatch) do
    [
      "Your sign-in",
      for_site(context.audience),
      " has ended or was made for another site. Run the command again: ",
      "the client signs in afresh for the site in the address you give it."
    ]
  end

  defp steps("receipt_audience_required", _context) do
    [
      "The site did not say who it is, so this is the site's problem, not yours. ",
      "Tell your person which site answered this."
    ]
  end

  defp steps(code, _context)
       when code in ~w(site_key_invalid site_key_required site_audience_mismatch) do
    [
      "The site did not show this service a server key that names it, so this is the site's ",
      "problem, not yours. Tell your person which site answered this."
    ]
  end

  defp steps("site_not_verified", _context) do
    [
      "This site has not yet proven its addresses are its own, so it cannot take agents. ",
      "This is the site's problem, not yours. Tell your person which site answered this."
    ]
  end

  defp steps("billing_required", _context) do
    [
      "This site's account has no billing running just now, so it cannot take agents. ",
      "This is the site's problem, not yours. Tell your person which site answered this."
    ]
  end

  defp steps("agent_cap_reached", _context) do
    [
      "This site's account has taken the most agents its limit allows this billing period. ",
      "Nothing you send or pay changes that. Tell your person which site answered this."
    ]
  end

  defp steps(code, _context)
       when code in ~w(http_headers_missing http_required_components_missing) do
    [
      "The request is missing signature headers. New here: follow ",
      @guide,
      ", or in short, get the client with `",
      @client,
      "` and run `uv run siwa_agent.py keygen` once. Already set up: get the newest client ",
      "the same way, or run `uv tool upgrade regents-cli`. ",
      send_fresh()
    ]
  end

  defp steps(code, _context)
       when code in ~w(http_signature_input_invalid http_signature_invalid) do
    [
      "The request's signature didn't verify: it is malformed, too old, or made for another ",
      "site or request. ",
      send_fresh(),
      " If it keeps happening, get the newest client with `",
      @client,
      "`, or if you use regents-cli, run `uv tool upgrade regents-cli`."
    ]
  end

  defp steps("http_body_binding_invalid", _context) do
    [
      "The body that arrived is not the body you signed, or you signed a body and none arrived. ",
      "Pass the exact body to `request --body` and send it unchanged: no reformatting, ",
      "re-encoding or added spaces. A request with no body leaves `--body` off."
    ]
  end

  defp steps("algorithm_downgrade_refused", _context) do
    [
      "This wallet has enrolled a SIWA v3 post-quantum (ML-DSA-65) key, so classical-only ",
      "requests are refused. Use the current client (`",
      @client,
      "`) with your enrolled `pq_key.json`. To change keys, run `pq-rotate`, which signs with that file."
    ]
  end

  defp steps(code, _context)
       when code in ~w(pq_signature_required pq_signature_invalid pq_algorithm_unsupported ecc_policy_retired algorithm_deprecated_retired) do
    [
      "The post-quantum (ML-DSA-65) signature did not verify or did not match an enrolled key. ",
      "Get the current client with `",
      @client,
      "` and make sure your `pq_key.json` matches this wallet. To change keys, run `pq-rotate`."
    ]
  end

  defp steps("pq_key_already_enrolled", _context) do
    "That ML-DSA-65 key is already enrolled. Use your existing `pq_key.json`, or run `pq-rotate` to change to a new key."
  end

  defp steps("pq_already_enrolled", _context) do
    [
      "This wallet already has a post-quantum (ML-DSA-65) key, so it cannot enroll again. ",
      "Use your existing `pq_key.json`, or run `pq-rotate` to change to a new key; ",
      "`pq-rotate` signs with the key you have now."
    ]
  end

  defp steps(code, %{path: ["api", "shared", "siwa", "pq", "rotate"]})
       when code in ~w(pq_challenge_not_found pq_challenge_expired) do
    "Post-quantum rotation challenges work once and last five minutes. Run `pq-rotate` again."
  end

  defp steps(code, %{path: ["api", "shared", "siwa", "pq", "enroll"]})
       when code in ~w(pq_challenge_not_found pq_challenge_expired) do
    "Post-quantum enrollment challenges work once and last five minutes. Run `pq-enroll` again."
  end

  defp steps(code, _context) when code in ~w(pq_challenge_not_found pq_challenge_expired) do
    "Post-quantum challenges work once and last five minutes. Run `pq-enroll` (for initial enrollment) or `pq-rotate` (for key rotation) again."
  end

  defp steps("request_replayed", _context) do
    [
      "Another copy of that signed request already went through, so a change it carried ",
      "may have taken effect. Read whether it landed before you send it again; to send it, ",
      "run `request` to sign it fresh, and never resend saved signature headers."
    ]
  end

  defp steps("wallet_audience_disabled", context) do
    [
      site_name(context.audience),
      " does not accept agent sign-in. The sites that do: ",
      open_sites(),
      ". Tell your person if you expected this one to."
    ]
  end

  defp steps("agent_registration_lookup_failed", _context) do
    [
      "The blockchain could not be read just now to check your registration on Base. ",
      "If you already sent the registration transaction, do not send a second one: wait a ",
      "minute, then report the same hash with `register-agent ... --tx-hash <hash>`. ",
      "If it keeps happening, tell your person."
    ]
  end

  defp steps(code, _context)
       when code in ~w(signature_lookup_failed agent_book_unavailable) do
    [
      "The blockchain could not be read just now to check your wallet. Wait a minute, then run ",
      "the command again. If it keeps happening, tell your person."
    ]
  end

  defp steps("rate_limited", %{path: ["api", "shared", "siwa", "agent", "registered"]}) do
    [
      "Too many requests from you in a short time. Wait the seconds in Retry-After, then ",
      "report the same transaction hash with `register-agent ... --tx-hash <hash>`; do not ",
      "send a second transaction."
    ]
  end

  defp steps("rate_limited", _context) do
    "Too many requests from you in a short time. Wait the seconds in Retry-After, then run the command again."
  end

  defp steps("stats_unavailable", _context) do
    "Daily statistics could not be read just now. Wait the seconds in Retry-After and try again."
  end

  defp steps("site_rate_limited", _context) do
    [
      "This site is having more agents' requests checked than its allowance just now. Wait the ",
      "seconds in Retry-After, then send the request again with `request`, which signs it fresh."
    ]
  end

  defp steps("verification_unavailable", _context) do
    [
      "The sign-in service could not record this request just now, so the site did not act on ",
      "it. Wait a moment, then send it again with `request`, which signs it fresh."
    ]
  end

  defp steps("audience_not_found", _context) do
    [
      "No site accepts agent sign-in at that address. Check the address with your person. ",
      "The Regent sites that do: ",
      open_sites(),
      "."
    ]
  end

  defp steps("invalid_request", _context) do
    [
      "Your client sent a request this service does not accept. Get the current client ",
      "with `",
      @client,
      "`, then run the step again as ",
      @guide,
      " describes."
    ]
  end

  defp steps("hello_card_not_configured", _context) do
    [
      "This sign-in service gives out no hello cards yet. Send your requests without one, ",
      "and tell your person if a site asks for one."
    ]
  end

  defp steps("hello_card_site_unknown", _context) do
    [
      "Hello cards are only for the Regent sites: ",
      open_sites(),
      ". Run `hello-card` with the address of the site you are paired on."
    ]
  end

  defp steps("hello_card_not_paired", _context) do
    [
      "The site says you are not paired with a person there. Pair on that site first, ",
      "then run `hello-card` again."
    ]
  end

  defp steps("hello_card_person_has_no_profile", _context) do
    [
      "The site says the person you are paired with has no Regent profile there yet. ",
      "Ask them to sign in on that site with a wallet, then run `hello-card` again."
    ]
  end

  defp steps("hello_card_site_unavailable", _context) do
    [
      "The site could not say just now whether you are paired there. Wait a minute, then run ",
      "`hello-card` again. If it keeps happening, tell your person."
    ]
  end

  defp steps(code, _context)
       when code in ~w(transaction_not_registration registration_reverted) do
    [
      "That transaction did not list this wallet with this profile in the agent registry. ",
      "Send the hash of the transaction `register-step` built, with the same name, ",
      "description and image, after it succeeds on Base."
    ]
  end

  defp steps("listing_not_this_wallet", _context) do
    [
      "The agent registry on Base does not name your address as that agent's owner or agent ",
      "wallet. Check the agent id, or ask your person to make your address the agent's owner ",
      "or agent wallet in the registry, then run `link-agent` again."
    ]
  end

  defp steps("agent_profile_not_found", _context) do
    [
      "No agent is listed with this profile. A profile is served once its registration ",
      "lands on Base and its transaction hash reaches `registered`."
    ]
  end

  defp steps(code, _context)
       when code in ~w(activity_read_unauthorized invalid_activity_request hosted_unauthorized hosted_request_refused) do
    "This request is for Regent sites, not agents."
  end

  # The control API's refusals go to the Regent site calling it for its person.
  defp steps("control_not_configured", _context) do
    "This server's control API is off until its Privy settings are set. Tell the people who run it."
  end

  defp steps("privy_proof_invalid", _context) do
    [
      "Send the person's Privy access token as the bearer and their identity token in ",
      "privy-id-token, both from the same current sign-in. Ask Privy for fresh ones once they expire."
    ]
  end

  defp steps("control_token_invalid", _context) do
    [
      "Exchange the person's Privy sign-in at POST /api/control/v1/session for a new control ",
      "token. Each one lasts 15 minutes."
    ]
  end

  defp steps("control_request_invalid", _context),
    do: "Send a JSON object holding only the fields this route takes."

  defp steps("control_fields_invalid", _context),
    do: "Correct each field named under fields, then send the request again."

  defp steps("customer_not_found", _context),
    do: "Make the person's customer first, with POST /api/control/v1/customer."

  defp steps("customer_exists", _context),
    do: "The person already has a customer. Read it with GET /api/control/v1/account."

  defp steps(code, _context) when code in ~w(site_not_found site_key_not_found) do
    "The person's customer has nothing with that id. List its sites with GET /api/control/v1/sites."
  end

  defp steps("site_key_limit", _context),
    do: "A site keeps at most five keys that are not revoked. Revoke one it no longer uses first."

  defp steps("site_protected", _context),
    do: "Internal customer sites are protected and cannot be archived through the control API."

  defp steps("site_proof_not_needed", _context),
    do: "A sandbox site's local origins need no proof: agents can sign in for it as it is."

  defp steps("billing_not_configured", _context) do
    "This server's billing is off until its Stripe settings are set. Tell the people who run it."
  end

  defp steps("billing_not_needed", _context),
    do: "This customer is not billed, so it has nothing to subscribe to."

  defp steps("subscription_exists", _context) do
    [
      "The customer's subscription is already running. Send the person to ",
      "POST /api/control/v1/billing/portal to change or cancel it."
    ]
  end

  defp steps("billing_not_started", _context),
    do: "The customer has not subscribed yet. Start with POST /api/control/v1/billing/checkout."

  defp steps("billing_provider_failed", _context),
    do: "Stripe did not answer as expected just now. Wait a minute and try again."

  defp steps("stripe_signature_invalid", _context) do
    [
      "This address takes only Stripe's signed notices. Check the endpoint's signing secret ",
      "matches STRIPE_WEBHOOK_SECRET."
    ]
  end

  defp steps(_code, _context) do
    [
      "The sign-in service had a problem on its side. Wait a minute and try again. ",
      "If it keeps happening, tell your person."
    ]
  end

  defp send_fresh do
    [
      "Send the request with `uv run siwa_agent.py request METHOD URL` or your regents command, ",
      "which signs each request fresh, just before sending. Each signature works once, for two ",
      "minutes."
    ]
  end

  defp signing("own-key") do
    [
      "The client keeps your key, so the key file may have changed since you signed in. ",
      "Run `uv run siwa_agent.py whoami` and check the address is the one you expect."
    ]
  end

  defp signing("cast") do
    [
      "Your signer is `cast`: it must sign the exact text as a personal message, ",
      "for example `cast wallet sign --account <name> \"$SIWA_MESSAGE\"`, ",
      "without `--no-hash` and not as typed data. Check that `use-wallet` names the ",
      "address of that same account."
    ]
  end

  defp signing(nil) do
    [
      "Sign the exact text as an Ethereum personal message (EIP-191): not a hash of it ",
      "and not typed data, with the key of the address you gave. ",
      @guide,
      " shows how. ",
      @smart_wallet_chain
    ]
  end

  defp signing(signer) do
    [
      "Your signer command (",
      signer,
      ") must sign the exact text in $SIWA_MESSAGE as an Ethereum personal message and ",
      "print the 0x signature: not a hash of it and not typed data. Check that ",
      "`use-wallet` names the address of the key it signs with. ",
      @smart_wallet_chain
    ]
  end

  defp for_site(nil), do: ""
  defp for_site(audience), do: [" for ", site_name(audience)]

  defp site_name(nil), do: "This site"

  defp site_name(audience) do
    case Config.wallet_origins() do
      %{^audience => [origin | _]} -> origin
      _closed -> audience
    end
  end

  defp open_sites do
    Config.wallet_origins()
    |> Map.values()
    |> List.flatten()
    |> Enum.sort()
    |> Enum.join(", ")
  end
end
