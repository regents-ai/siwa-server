defmodule SiwaServer.Config do
  @moduledoc """
  The SIWA settings, checked once where they come in.

  `config/runtime.exs` reads the environment when the server starts and parses
  each list with the `!` functions here, which raise on anything outside the
  contract; every positive integer is checked there too. Everything else reads
  the values back as they are.

  The chain RPC URLs are the exception: they are read from the environment on
  every call, trimmed, and are `nil` when unset or blank.
  """

  @site_regex ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @key_regex ~r/\A[A-Za-z0-9_-]{32,}\z/
  # Labels of at most 63 characters; the last starts with a letter, so no host is a number.
  @origin_regex ~r/\Ahttps:\/\/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @local_origin_regex ~r/\Ahttp:\/\/localhost:[1-9][0-9]{0,4}\z/

  def base_rpc_url, do: env_url("BASE_RPC_URL")
  def ethereum_rpc_url, do: env_url("ETHEREUM_RPC_URL")
  def world_rpc_url, do: env_url("WORLD_RPC_URL")

  @spec receipt_secret() :: {:ok, String.t()} | {:error, {500, String.t(), String.t()}}
  def receipt_secret do
    case Keyword.get(siwa(), :receipt_secret) do
      nil -> {:error, {500, "siwa_not_configured", "SIWA receipt secret is not configured"}}
      secret -> {:ok, secret}
    end
  end

  def nonce_ttl_seconds, do: Keyword.fetch!(siwa(), :nonce_ttl_seconds)
  def receipt_ttl_seconds, do: Keyword.fetch!(siwa(), :receipt_ttl_seconds)

  @doc """
  How long a site may check an agent's requests that read itself after this
  server verified one (`SiwaServer.Siwa.HttpVerifier`).
  """
  def lease_seconds, do: Keyword.fetch!(siwa(), :lease_seconds)

  def http_signature_tolerance_seconds,
    do: Keyword.fetch!(siwa(), :http_signature_tolerance_seconds)

  @doc "Each audience that accepts wallet sign-in and its origins, first one named in the challenge."
  @spec wallet_origins() :: %{String.t() => [String.t(), ...]}
  def wallet_origins, do: Keyword.fetch!(siwa(), :wallet_origins)

  def keystore_password, do: Keyword.fetch!(siwa(), :keystore_password)

  @doc """
  Which runtime plane this node serves (`:all` default, `:verify` for
  horizontally scaled verification replicas without Oban worker queues, or
  `:control` for dedicated control/billing worker nodes).
  """
  @spec runtime_plane() :: :all | :verify | :control
  def runtime_plane, do: Application.get_env(:siwa_server, :runtime_plane, :all)

  @doc "Parses `SIWA_RUNTIME_PLANE` (`all`, `verify`, or `control`)."
  @spec runtime_plane!(String.t() | nil) :: :all | :verify | :control
  def runtime_plane!(nil), do: :all
  def runtime_plane!("all"), do: :all
  def runtime_plane!("verify"), do: :verify
  def runtime_plane!("control"), do: :control

  def runtime_plane!(other) do
    raise ArgumentError,
          "SIWA_RUNTIME_PLANE must be all, verify, or control, got #{inspect(other)}"
  end

  @doc """
  Whether legacy keyless `HttpVerifier.verify/2` is enabled for `SIWA_WALLET_ORIGINS`.
  Defaults to `true`; flip `SIWA_ALLOW_KEYLESS_VERIFY=false` once all internal Regent
  sites have migrated to `internal` server keys (`siwa_sk_*`).
  """
  @spec allow_keyless_verify?() :: boolean()
  def allow_keyless_verify?, do: Keyword.get(siwa(), :allow_keyless_verify, true)

  @doc """
  The Privy app id and public verification key a person's sign-in is checked
  with, as `RegentPrivy.Session.verify/2` options, or `:error` while either is
  unset: the control API is then off.
  """
  @spec privy() :: {:ok, keyword()} | :error
  def privy do
    privy = Application.fetch_env!(:siwa_server, :privy)

    case {Keyword.fetch!(privy, :app_id), Keyword.fetch!(privy, :verification_key)} do
      {app_id, key} when is_binary(app_id) and is_binary(key) ->
        {:ok, [app_id: app_id, verification_key: key]}

      _unset ->
        :error
    end
  end

  defmodule Stripe do
    @moduledoc """
    Stripe billing settings with secret fields redacted from `Inspect` output so
    exceptions, crash logs, and IEx sessions never reveal live credentials.
    """

    @derive {Inspect, except: [:secret_key, :webhook_secret]}
    defstruct [
      :secret_key,
      :webhook_secret,
      :price_id,
      :accepted_price_ids,
      :meter_event_name,
      :portal_origins
    ]

    @type t :: %__MODULE__{
            secret_key: String.t(),
            webhook_secret: String.t(),
            price_id: String.t(),
            accepted_price_ids: [String.t(), ...],
            meter_event_name: String.t(),
            portal_origins: [String.t(), ...]
          }
  end

  @doc """
  The Stripe settings billing runs on, or `:error` while any is unset: billing
  is then off. The secret key, the webhook signing secret, the one price
  customers subscribe to, the meter event name its usage is reported under, and
  the origins of the pages a person may return to from Stripe.
  """
  @spec stripe() :: {:ok, Stripe.t()} | :error
  def stripe do
    stripe = Application.fetch_env!(:siwa_server, :stripe) |> Map.new()

    stripe =
      Map.update(stripe, :accepted_price_ids, [], fn ids ->
        if ids == [] and is_binary(stripe[:price_id]), do: [stripe[:price_id]], else: ids
      end)

    if Enum.all?(Map.values(stripe), &(&1 not in [nil, []])),
      do: {:ok, struct!(Stripe, stripe)},
      else: :error
  end

  @doc """
  Combines the primary `STRIPE_PRICE_ID` with any comma-separated legacy or
  transition price IDs in `STRIPE_ACCEPTED_PRICE_IDS`. Always includes the
  primary price ID first when set.
  """
  @spec stripe_accepted_price_ids!(String.t() | nil, String.t() | nil) :: [String.t()]
  def stripe_accepted_price_ids!(primary, extras) do
    extra_ids = if is_binary(extras), do: entries(extras), else: []
    primary_list = if is_binary(primary), do: [primary], else: []
    Enum.uniq(primary_list ++ extra_ids)
  end

  @doc "The Stripe secret key, or nil while unset."
  @spec stripe_secret_key() :: String.t() | nil
  def stripe_secret_key, do: Application.fetch_env!(:siwa_server, :stripe)[:secret_key]

  @doc """
  Parses `SIWA_PORTAL_ORIGINS`, the origins of the pages a person may come back
  to from Stripe's checkout and billing pages, comma separated, each `https://`
  in the one spelling `wallet_origins!/2` takes. Unset or empty is none.
  """
  @spec portal_origins!(String.t() | nil) :: [String.t()]
  def portal_origins!(nil), do: []

  def portal_origins!(value) do
    value
    |> entries()
    |> Enum.map(fn origin ->
      origin = String.replace_suffix(origin, "/", "")

      unless https_origin?(origin) do
        raise ArgumentError,
              "SIWA_PORTAL_ORIGINS origin #{inspect(origin)} must be https:// and a lowercase host, with nothing else"
      end

      origin
    end)
    |> Enum.uniq()
  end

  @doc """
  The hello card signing keys (`SiwaServer.HelloCard`), each a 32-byte Ed25519
  seed: the first signs and every one is published. None while
  `SIWA_CARD_KEYS` is unset, and hello cards are then off.
  """
  @spec card_keys() :: [<<_::256>>]
  def card_keys, do: Keyword.fetch!(siwa(), :card_keys)

  @doc """
  Parses `SIWA_CARD_KEYS`: one or two different Ed25519 private key seeds, comma
  separated, each 32 bytes as unpadded base64url in its one spelling. Unset or
  empty is none. The error never repeats the value, since it is secret.
  """
  @spec card_keys!(String.t() | nil) :: [<<_::256>>]
  def card_keys!(nil), do: []

  def card_keys!(value) do
    seeds =
      value
      |> entries()
      |> Enum.map(fn entry ->
        with {:ok, <<_::binary-size(32)>> = seed} <- Base.url_decode64(entry, padding: false),
             ^entry <- Base.url_encode64(seed, padding: false) do
          seed
        else
          _malformed ->
            raise ArgumentError,
                  "SIWA_CARD_KEYS entries must each be 32 bytes as unpadded base64url"
        end
      end)

    unless length(seeds) in 1..2 and Enum.uniq(seeds) == seeds do
      raise ArgumentError, "SIWA_CARD_KEYS must hold one or two different keys"
    end

    seeds
  end

  @doc """
  Optional ML-DSA-65 hello card signing keypairs (`SiwaServer.HelloCard`),
  each a `{public_key_1952, private_key_4032}` tuple parsed from
  `SIWA_CARD_PQ_KEYS`. Empty list while unset, leaving v2 Ed25519 JWKS and
  hello cards unchanged.
  """
  @spec card_pq_keys() :: [{binary(), binary()}]
  def card_pq_keys, do: Keyword.get(siwa(), :card_pq_keys, [])

  @doc """
  Parses `SIWA_CARD_PQ_KEYS`: one or two comma-separated `<pub>.<priv>` pairs,
  each part unpadded base64url (1,952-byte ML-DSA-65 public key and 4,032-byte
  ML-DSA-65 private key). Unset or empty is `[]`. Never echoes secrets on error.
  """
  @spec card_pq_keys!(String.t() | nil) :: [{binary(), binary()}]
  def card_pq_keys!(nil), do: []

  def card_pq_keys!(value) do
    pairs =
      value
      |> entries()
      |> Enum.map(&parse_pq_card_key!/1)

    unless length(pairs) in 1..2 and Enum.uniq(pairs) == pairs do
      raise ArgumentError, "SIWA_CARD_PQ_KEYS must hold one or two different keypairs"
    end

    pairs
  end

  defp parse_pq_card_key!(entry) do
    with [pub_b64, priv_b64] <- String.split(entry, ".", parts: 2),
         {:ok, <<_::binary-size(1_952)>> = pub} <- Base.url_decode64(pub_b64, padding: false),
         {:ok, <<_::binary-size(4_032)>> = priv} <- Base.url_decode64(priv_b64, padding: false),
         ^pub_b64 <- Base.url_encode64(pub, padding: false),
         ^priv_b64 <- Base.url_encode64(priv, padding: false) do
      {pub, priv}
    else
      _malformed ->
        raise ArgumentError,
              "SIWA_CARD_PQ_KEYS entries must each be <base64url(1952B pub)>.<base64url(4032B priv)>"
    end
  end

  @doc "Whether `name` is a site's name, the audience its agents sign in for."
  @spec site_name?(String.t()) :: boolean()
  def site_name?(name), do: Regex.match?(@site_regex, name)

  @doc "Whether `origin` is a public site's origin, in its one spelling (`wallet_origins!/2`)."
  @spec https_origin?(String.t()) :: boolean()
  def https_origin?(origin), do: Regex.match?(@origin_regex, origin)

  @doc "Whether `origin` is a site run on a computer for local work: `http://localhost:<port>`."
  @spec local_origin?(String.t()) :: boolean()
  def local_origin?(origin), do: Regex.match?(@local_origin_regex, origin)

  @doc "The site whose activity read key the Authorization header presents."
  @spec activity_reader(String.t()) :: {:ok, String.t()} | :error
  def activity_reader(authorization),
    do: key_owner(Keyword.fetch!(siwa(), :activity_readers), authorization)

  @doc """
  Resolves the activity reader from the request's `authorization` header
  values, separating absent or blank credentials (`:missing_key`) from a
  non-empty presented key that matches no configured site (`:invalid_key`).
  """
  @spec authorize_activity_reader([String.t()]) ::
          {:ok, String.t()} | {:error, :missing_key | :invalid_key}
  def authorize_activity_reader(headers) when is_list(headers),
    do: authorize_site_key(Keyword.fetch!(siwa(), :activity_readers), headers)

  @doc "The site whose hosted signing key the Authorization header presents."
  @spec hosted_signer(String.t()) :: {:ok, String.t()} | :error
  def hosted_signer(authorization),
    do: key_owner(Keyword.fetch!(siwa(), :hosted_signers), authorization)

  @doc """
  Resolves the hosted signer from the request's `authorization` header
  values, separating absent or blank credentials (`:missing_key`) from a
  non-empty presented key that matches no configured site (`:invalid_key`).
  """
  @spec authorize_hosted_signer([String.t()]) ::
          {:ok, String.t()} | {:error, :missing_key | :invalid_key}
  def authorize_hosted_signer(headers) when is_list(headers),
    do: authorize_site_key(Keyword.fetch!(siwa(), :hosted_signers), headers)

  @doc """
  Parses `SIWA_ACTIVITY_READERS`, the sites allowed to read wallet activity, as
  a comma-separated list of `site=key` entries. It must name at least one site.
  """
  @spec activity_readers!(String.t()) :: %{String.t() => String.t()}
  def activity_readers!(value) do
    readers = site_keys!(value, "SIWA_ACTIVITY_READERS")

    if readers == %{} do
      raise ArgumentError, "SIWA_ACTIVITY_READERS must name at least one site"
    end

    readers
  end

  @doc """
  Parses `SIWA_HOSTED_SIGNERS`, the sites allowed to ask for hosted signing, as
  a comma-separated list of `site=key` entries. The site name is the audience
  every request it signs is bound to. An empty list lets no site sign.
  """
  @spec hosted_signers!(String.t()) :: %{String.t() => String.t()}
  def hosted_signers!(value), do: site_keys!(value, "SIWA_HOSTED_SIGNERS")

  @doc """
  Checks `SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS`. A signed request may last no
  longer than the tolerance, so the tolerance is at least the contract's
  signing lifetime, the one every helper signs for.
  """
  @spec http_signature_tolerance_seconds!(pos_integer()) :: pos_integer()
  def http_signature_tolerance_seconds!(seconds) do
    lifetime = Siwa.Contract.lifetime_seconds()

    if seconds < lifetime do
      raise ArgumentError,
            "SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS must be at least #{lifetime}, the contract's signing lifetime"
    end

    seconds
  end

  @doc """
  Parses `SIWA_WALLET_ORIGINS`, the approved audience-to-origin table for
  wallet sign-in.

  The value is a comma-separated list of `audience=origin` entries, for example
  `patchbay=https://patchbay.help,keyfleet=https://keyfleet.example`. An audience
  may list several origins, one entry each; its first entry is the origin the
  sign-in challenge names. No origin appears twice, so every origin belongs to
  exactly one audience. Each origin is written in its one spelling: `https://`
  and a lowercase host name, with no port, trailing dot, credentials, path, query or
  fragment (one trailing slash is dropped). A host is a name, never a number: its
  last label starts with a letter, and no label is longer than 63 characters. An empty or missing value
  disables wallet sign-in for every audience. Callers never supply origins; only
  this table does.

  A server run on a computer for local work (`local: true`, every environment
  but production) also accepts `http://localhost:<port>`, so a site run there
  can check the requests its agents sign for it.
  """
  @spec wallet_origins!(String.t() | nil, keyword()) :: %{String.t() => [String.t(), ...]}
  def wallet_origins!(nil, _opts), do: %{}

  def wallet_origins!(value, opts) do
    local = Keyword.get(opts, :local, false)
    entries = value |> entries() |> Enum.map(&origin_entry!(&1, local))

    duplicate =
      entries
      |> Enum.map(&elem(&1, 1))
      |> Enum.frequencies()
      |> Enum.find_value(fn {origin, count} -> if count > 1, do: origin end)

    if duplicate do
      raise ArgumentError, "SIWA_WALLET_ORIGINS lists the origin #{duplicate} twice"
    end

    Enum.group_by(entries, &elem(&1, 0), &elem(&1, 1))
  end

  defp siwa, do: Application.fetch_env!(:siwa_server, :siwa)

  defp env_url(name) do
    case name |> System.get_env("") |> String.trim() do
      "" -> nil
      url -> url
    end
  end

  defp authorize_site_key(keys, [presented]) when is_binary(presented) do
    if blank_authorization?(presented) do
      {:error, :missing_key}
    else
      case key_owner(keys, presented) do
        {:ok, site} -> {:ok, site}
        :error -> {:error, :invalid_key}
      end
    end
  end

  defp authorize_site_key(_keys, headers) do
    if Enum.all?(headers, &blank_authorization?/1),
      do: {:error, :missing_key},
      else: {:error, :invalid_key}
  end

  defp blank_authorization?(value) when is_binary(value) do
    trimmed = String.trim(value)
    trimmed == "" or String.downcase(trimmed) == "bearer"
  end

  defp blank_authorization?(_other), do: true

  defp key_owner(keys, authorization) do
    Enum.find_value(keys, :error, fn {site, key} ->
      if Plug.Crypto.secure_compare(authorization, "Bearer " <> key), do: {:ok, site}
    end)
  end

  # Each key is at least 32 characters, and no two sites share a name or a key,
  # so every key names exactly one site and replacing one leaves the others.
  defp site_keys!(value, env_name) do
    keys =
      value
      |> entries()
      |> Enum.reduce(%{}, fn entry, keys ->
        {site, key} = site_key!(entry, env_name)

        if Map.has_key?(keys, site) do
          raise ArgumentError, "#{env_name} lists the site #{site} twice"
        end

        Map.put(keys, site, key)
      end)

    if keys |> Map.values() |> Enum.uniq() |> length() != map_size(keys) do
      raise ArgumentError, "#{env_name} gives two sites the same key"
    end

    keys
  end

  defp site_key!(entry, env_name) do
    with [site, key] <- String.split(entry, "=", parts: 2),
         site = String.trim(site),
         key = String.trim(key),
         true <- site_name?(site),
         true <- Regex.match?(@key_regex, key) do
      {site, key}
    else
      _invalid ->
        raise ArgumentError,
              "#{env_name} entries must look like site=key, with a key of at least 32 letters, digits, - or _"
    end
  end

  defp origin_entry!(entry, local) do
    case String.split(entry, "=", parts: 2) do
      [audience, origin] ->
        audience = String.trim(audience)
        origin = origin |> String.trim() |> String.replace_suffix("/", "")

        unless site_name?(audience) do
          raise ArgumentError,
                "SIWA_WALLET_ORIGINS audience #{inspect(audience)} is not a valid name"
        end

        unless https_origin?(origin) or (local and local_origin?(origin)) do
          raise ArgumentError,
                "SIWA_WALLET_ORIGINS origin #{inspect(origin)} must be https:// and a lowercase host, with nothing else"
        end

        {audience, origin}

      _ ->
        raise ArgumentError,
              "SIWA_WALLET_ORIGINS entries must look like audience=https://origin, got #{inspect(entry)}"
    end
  end

  defp entries(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
