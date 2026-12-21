import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/siwa_server start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :siwa_server, SiwaServerWeb.Endpoint, server: true
end

current_siwa = Application.get_env(:siwa_server, :siwa, [])
current_siwa_cleanup = Application.get_env(:siwa_server, :siwa_cleanup, [])
current_privy = Application.get_env(:siwa_server, :privy, [])

env_integer = fn name, default ->
  case System.get_env(name) do
    value when is_binary(value) and value != "" ->
      case Integer.parse(value) do
        {parsed, ""} when parsed > 0 -> parsed
        _ -> raise("environment variable #{name} must be a positive integer.")
      end

    _ ->
      default
  end
end

env_value = fn name, default ->
  case String.trim(System.get_env(name, "")) do
    "" -> default
    value -> value
  end
end

env_boolean = fn name, default ->
  case System.get_env(name) do
    "true" ->
      true

    "1" ->
      true

    "false" ->
      false

    "0" ->
      false

    nil ->
      default

    value ->
      raise("environment variable #{name} must be true, false, 1, or 0, got #{inspect(value)}.")
  end
end

required_env = fn name ->
  case System.get_env(name) do
    value when is_binary(value) ->
      trimmed = String.trim(value)
      if trimmed == "", do: raise("environment variable #{name} is missing."), else: trimmed

    _ ->
      raise("environment variable #{name} is missing.")
  end
end

prod? = config_env() == :prod
migrating? = System.get_env("SIWA_RELEASE_COMMAND") == "migrate"
prod_runtime? = prod? and not migrating?
port = String.to_integer(System.get_env("PORT", "4000"))

receipt_secret =
  if prod_runtime?,
    do: required_env.("SIWA_RECEIPT_SECRET"),
    else: env_value.("SIWA_RECEIPT_SECRET", Keyword.fetch!(current_siwa, :receipt_secret))

keystore_password =
  if prod_runtime?,
    do: required_env.("KEYSTORE_PASSWORD"),
    else: env_value.("KEYSTORE_PASSWORD", Keyword.fetch!(current_siwa, :keystore_password))

activity_readers =
  case env_value.("SIWA_ACTIVITY_READERS", nil) do
    nil when prod_runtime? -> required_env.("SIWA_ACTIVITY_READERS")
    nil -> Keyword.fetch!(current_siwa, :activity_readers)
    value -> SiwaServer.Config.activity_readers!(value)
  end

if prod_runtime?, do: required_env.("BASE_RPC_URL")
if prod_runtime?, do: required_env.("ETHEREUM_RPC_URL")
if prod_runtime?, do: required_env.("WORLD_RPC_URL")

config :siwa_server, SiwaServerWeb.Endpoint, http: [port: port]

wallet_origins =
  SiwaServer.Config.wallet_origins!(System.get_env("SIWA_WALLET_ORIGINS"),
    local: not prod_runtime?
  )

hosted_signers =
  case env_value.("SIWA_HOSTED_SIGNERS", nil) do
    nil -> Keyword.fetch!(current_siwa, :hosted_signers)
    value -> SiwaServer.Config.hosted_signers!(value)
  end

config :siwa_server, :siwa,
  wallet_origins: wallet_origins,
  nonce_ttl_seconds:
    env_integer.("SIWA_NONCE_TTL_SECONDS", Keyword.fetch!(current_siwa, :nonce_ttl_seconds)),
  receipt_ttl_seconds:
    env_integer.("SIWA_RECEIPT_TTL_SECONDS", Keyword.fetch!(current_siwa, :receipt_ttl_seconds)),
  http_signature_tolerance_seconds:
    "SIWA_HTTP_SIGNATURE_TOLERANCE_SECONDS"
    |> env_integer.(Keyword.fetch!(current_siwa, :http_signature_tolerance_seconds))
    |> SiwaServer.Config.http_signature_tolerance_seconds!(),
  receipt_secret: receipt_secret,
  card_keys: SiwaServer.Config.card_keys!(env_value.("SIWA_CARD_KEYS", nil)),
  card_pq_keys: SiwaServer.Config.card_pq_keys!(env_value.("SIWA_CARD_PQ_KEYS", nil)),
  activity_readers: activity_readers,
  hosted_signers: hosted_signers,
  keystore_password: keystore_password,
  allow_keyless_verify:
    env_boolean.(
      "SIWA_ALLOW_KEYLESS_VERIFY",
      Keyword.get(current_siwa, :allow_keyless_verify, true)
    )

config :siwa_server, :siwa_cleanup,
  batch_size:
    env_integer.("SIWA_CLEANUP_BATCH_SIZE", Keyword.fetch!(current_siwa_cleanup, :batch_size))

config :siwa_server,
       :runtime_plane,
       SiwaServer.Config.runtime_plane!(env_value.("SIWA_RUNTIME_PLANE", nil))

# Both are public values: the Privy app id and its ES256 verification key, one PEM block.
# Production starts without them; the control API then refuses every request.
config :siwa_server, :privy,
  app_id: env_value.("PRIVY_APP_ID", Keyword.fetch!(current_privy, :app_id)),
  verification_key:
    env_value.("PRIVY_VERIFICATION_KEY", Keyword.fetch!(current_privy, :verification_key))

# Billing through Stripe: all five set turns it on, any one unset leaves it off
# (SiwaServer.Config.stripe/0). Off production, the secret key may instead come
# from a file holding a Stripe test-mode key, STRIPE_TEST_KEY_FILE.
stripe_secret_key =
  case {env_value.("STRIPE_SECRET_KEY", nil), env_value.("STRIPE_TEST_KEY_FILE", nil)} do
    {key, nil} ->
      key

    {nil, path} when not prod? ->
      key = path |> File.read!() |> String.trim()

      unless String.starts_with?(key, ["sk_test_", "rk_test_"]),
        do: raise("STRIPE_TEST_KEY_FILE must hold a Stripe test-mode key.")

      key

    {_key, _path} ->
      raise("set STRIPE_SECRET_KEY, or off production STRIPE_TEST_KEY_FILE, not both.")
  end

stripe_price_id = env_value.("STRIPE_PRICE_ID", nil)

config :siwa_server, :stripe,
  secret_key: stripe_secret_key,
  webhook_secret: env_value.("STRIPE_WEBHOOK_SECRET", nil),
  price_id: stripe_price_id,
  accepted_price_ids:
    SiwaServer.Config.stripe_accepted_price_ids!(
      stripe_price_id,
      env_value.("STRIPE_ACCEPTED_PRICE_IDS", nil)
    ),
  meter_event_name: env_value.("STRIPE_METER_EVENT_NAME", nil),
  portal_origins: SiwaServer.Config.portal_origins!(env_value.("SIWA_PORTAL_ORIGINS", nil))

if prod? do
  maybe_ipv6 = if env_boolean.("ECTO_IPV6", false), do: [:inet6], else: []

  database_config =
    if System.get_env("SIWA_RELEASE_COMMAND") == "migrate" do
      migration_url = required_env.("MIGRATION_DATABASE_URL")
      SiwaServer.DatabaseConfig.release_config!(migration_url, maybe_ipv6)
    else
      database_url = required_env.("DATABASE_URL")
      SiwaServer.DatabaseConfig.runtime_config!(database_url, maybe_ipv6)
    end

  config :siwa_server, SiwaServer.Repo, database_config

  if prod_runtime? do
    # The secret key base is used to sign/encrypt cookies and other secrets.
    # A default value is used in config/dev.exs but you
    # want to use a different value for prod and you most likely don't want
    # to check this value into version control, so we use an environment
    # variable instead.
    secret_key_base =
      required_env.("SECRET_KEY_BASE")

    host = required_env.("PHX_HOST")

    config :siwa_server, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

    config :siwa_server, SiwaServerWeb.Endpoint,
      url: [host: host, port: 443, scheme: "https"],
      http: [
        # Enable IPv6 and bind on all interfaces.
        # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
        # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
        # for details about using IPv6 vs IPv4 and loopback vs public addresses.
        ip: {0, 0, 0, 0, 0, 0, 0, 0}
      ],
      secret_key_base: secret_key_base
  end
end
