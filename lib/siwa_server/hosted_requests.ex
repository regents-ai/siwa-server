defmodule SiwaServer.HostedRequests do
  @moduledoc """
  Signing for an account's persistent hosted connection (Patchbay's ChatGPT app,
  Keyfleet's Claude connector and ChatGPT app, and the Claude connectors of the
  template, `ash-template`, and Chainagent), asked for by a site with its own hosted
  signing key (`SiwaServer.Config.hosted_signer/1`).

  The calling site is the audience of everything signed, and each connection's
  key belongs to the site that registered it: the stored signer is named from
  the site and the site's connection key together, so one site cannot reach
  another site's connections. This service signs only each site's identity
  reads and pairing (for its own harnesses), and Patchbay's free participation;
  never arbitrary messages, transactions or payment requests. Products still
  verify every resulting request through the ordinary SIWA verifier and apply
  their own permissions.

  Each connection's signing key is one row of `siwa_hosted_identities`,
  encrypted with the key store password, so every machine signs with the same
  key. A key is made the first time its connection registers and is never
  exported or replaced.
  """

  import Ecto.Query

  alias SiwaKeyring.HostedIdentity
  alias SiwaServer.{Audiences, Config, Repo}
  alias SiwaServer.Siwa.Wallet

  @table "siwa_hosted_identities"
  @database_faults [DBConnection.ConnectionError, Postgrex.Error]

  @doc """
  Registers a connection (`"register"`), answering with its signer's address,
  or signs one of the site's allowed requests for it (`"sign"`).
  """
  def handle(site, %{"operation" => "register", "identity_key" => key} = params)
      when map_size(params) == 2 do
    with {:ok, identity} <- identity(site, key),
         :ok <- create_once(identity),
         {:ok, signer} <- signer(identity),
         {:ok, address} <- Siwa.RemoteSigner.get_address(signer) do
      {:ok, %{address: address}}
    end
  rescue
    _error in @database_faults -> {:error, :service_unavailable}
  end

  def handle(
        site,
        %{"operation" => "sign", "identity_key" => key, "request" => request} = params
      )
      when map_size(params) == 3 do
    with {:ok, authority, request} <- authority(site, request),
         :ok <- allowed_request(site, request),
         {:ok, identity} <- identity(site, key),
         {:ok, signer} <- signer(identity),
         {:ok, address} <- Siwa.RemoteSigner.get_address(signer),
         {:ok, receipt} <- receipt(signer, address, site),
         {:ok, secret} <- Config.receipt_secret() do
      Siwa.sign_authenticated_request(
        %{
          method: request["method"],
          path: request["path"],
          authority: authority,
          body: request["body"],
          headers: %{}
        },
        receipt,
        signer,
        receipt_secret: secret,
        audience: site,
        # A sign-in audience: `authority/2` found its hosts.
        wallet_audiences: [site]
      )
    end
  rescue
    _error in @database_faults -> {:error, :service_unavailable}
  end

  def handle(_site, _params), do: {:error, :hosted_request_not_allowed}

  @doc """
  Whether the key store password opens the stored keys, tried on one; `:ok`
  when none is stored. A database that cannot be read answers its error.
  `repo_opts` go to the read, such as a readiness probe's timeout.
  """
  @spec keys_readable(keyword()) :: :ok | {:error, :hosted_key_unreadable | Exception.t()}
  def keys_readable(repo_opts \\ []) do
    case Repo.query("SELECT encrypted_wallet FROM siwa_hosted_identities LIMIT 1", [], repo_opts) do
      {:ok, %{rows: []}} -> :ok
      {:ok, %{rows: [[encrypted]]}} -> with {:ok, _signer} <- open(encrypted), do: :ok
      {:error, error} -> {:error, error}
    end
  rescue
    error in @database_faults -> {:error, error}
  end

  defp signer(identity) do
    case Repo.one(from(h in @table, where: h.identity == ^identity, select: h.encrypted_wallet)) do
      nil -> {:error, :wallet_missing}
      encrypted -> open(encrypted)
    end
  end

  # Every key is encrypted with the one password, so a stored key that does not
  # open means the password is not the one the keys were made with.
  defp open(encrypted) do
    case HostedIdentity.signer(encrypted, Config.keystore_password()) do
      {:error, :keystore_decrypt_failed} -> {:error, :hosted_key_unreadable}
      opened -> opened
    end
  end

  # Two machines registering one identity at once both keep the first key stored.
  # No key is made while the stored keys do not open, so every key stays under
  # the one password.
  defp create_once(identity) do
    if Repo.exists?(from(h in @table, where: h.identity == ^identity)) do
      :ok
    else
      with :ok <- stored_keys_open(),
           {:ok, encrypted} <- HostedIdentity.new(Config.keystore_password()) do
        Repo.insert_all(@table, [%{identity: identity, encrypted_wallet: encrypted}],
          on_conflict: :nothing
        )

        :ok
      end
    end
  end

  # A database that cannot be read fails the request like every other read here,
  # rather than answering as a refused request.
  defp stored_keys_open do
    case keys_readable() do
      {:error, exception} when is_exception(exception) -> raise exception
      result -> result
    end
  end

  # The request is sent to one of the site's own hosts, so it is refused at any other.
  defp authority(site, %{"authority" => authority} = request) do
    if authority in Audiences.authorities(site),
      do: {:ok, authority, Map.delete(request, "authority")},
      else: {:error, :hosted_request_not_allowed}
  end

  defp authority(_site, _request), do: {:error, :hosted_request_not_allowed}

  defp identity(site, key) when is_binary(key) do
    if Regex.match?(~r/\A[a-f0-9]{64}\z/, key) do
      {:ok, :crypto.hash(:sha256, site <> "\n" <> key) |> Base.encode16(case: :lower)}
    else
      {:error, :hosted_request_not_allowed}
    end
  end

  defp identity(_site, _key), do: {:error, :hosted_request_not_allowed}

  # Every site's identity reads, and the harnesses each site may pair.
  @reads ["/api/agents/v1/whoami", "/api/agents/v1/me"]
  @harnesses %{
    "patchbay" => ["chatgpt"],
    "keyfleet" => ["claude", "chatgpt"],
    "ash-template" => ["claude"],
    "chainagent" => ["claude"],
    "regents" => ["claude"]
  }

  defp allowed_request(site, %{"method" => "GET", "path" => path} = r)
       when map_size(r) == 2 and is_map_key(@harnesses, site) do
    if path in @reads, do: :ok, else: {:error, :hosted_request_not_allowed}
  end

  defp allowed_request(
         site,
         %{
           "method" => "POST",
           "path" => "/api/agents/v1/pair",
           "body" => body
         } = r
       )
       when map_size(r) == 3 and is_map_key(@harnesses, site) do
    with {:ok, %{"code" => code, "name" => name, "harness" => harness} = args} <- decode(body),
         true <- harness in @harnesses[site],
         true <- map_size(args) == 3 and is_binary(code) and byte_size(code) in 1..128,
         true <- is_binary(name) and String.length(name) in 1..100 do
      :ok
    else
      _ -> {:error, :hosted_request_not_allowed}
    end
  end

  defp allowed_request(
         "patchbay",
         %{
           "method" => "POST",
           "path" => "/chatgpt/agent/mcp",
           "body" => body
         } = r
       )
       when map_size(r) == 3 do
    with {:ok,
          %{
            "jsonrpc" => "2.0",
            "method" => "tools/call",
            "params" => %{"name" => name, "arguments" => args} = params
          } = message} <- decode(body),
         true <- Map.keys(message) -- ~w(jsonrpc id method params) == [],
         true <- map_size(params) == 2 and is_map(args) and not is_struct(args),
         true <- name in ["ask_question", "post_reply"] do
      :ok
    else
      _ -> {:error, :hosted_request_not_allowed}
    end
  end

  defp allowed_request(_, _), do: {:error, :hosted_request_not_allowed}

  # A body naming one key twice is refused: the check reads the first copy, and a site
  # reading the last would act on something that was never checked.
  defp decode(body) when is_binary(body) and byte_size(body) <= 32_768 do
    with {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects),
         {:ok, value} <- plain(ordered) do
      {:ok, value}
    else
      _ -> {:error, :hosted_request_not_allowed}
    end
  end

  defp decode(_), do: {:error, :hosted_request_not_allowed}

  defp plain(%Jason.OrderedObject{values: values}) do
    Enum.reduce_while(values, {:ok, %{}}, fn {key, value}, {:ok, map} ->
      with false <- is_map_key(map, key),
           {:ok, value} <- plain(value) do
        {:cont, {:ok, Map.put(map, key, value)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp plain(list) when is_list(list) do
    Enum.reduce_while(Enum.reverse(list), {:ok, []}, fn value, {:ok, values} ->
      case plain(value) do
        {:ok, value} -> {:cont, {:ok, [value | values]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp plain(value), do: {:ok, value}

  defp receipt(signer, address, audience) do
    fields = %{"wallet_address" => address, "chain_id" => 8453, "audience" => audience}

    with {:ok, %{"data" => challenge}} <- Wallet.issue_nonce(fields),
         {:ok, signature} <- Siwa.RemoteSigner.sign_message(signer, challenge["message"]),
         {:ok, %{"data" => %{"receipt" => receipt}}} <-
           Wallet.verify(
             Map.merge(fields, %{
               "nonce" => challenge["nonce"],
               "message" => challenge["message"],
               "signature" => signature
             })
           ) do
      {:ok, receipt}
    else
      {:error, {status, _code, _message}} when status >= 500 ->
        {:error, :service_unavailable}

      error ->
        error
    end
  end
end
