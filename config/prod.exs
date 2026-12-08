import Config

# Force using SSL in production. This also sets the "strict-security-transport" header,
# known as HSTS. If you have a health check endpoint, you may want to exclude it below.
# Note `:force_ssl` is required to be set at compile-time.
config :siwa_server, SiwaServerWeb.Endpoint,
  force_ssl: [
    rewrite_on: [:x_forwarded_proto],
    exclude: [
      # paths: ["/health"],
      hosts: ["localhost", "127.0.0.1"]
    ]
  ]

# Every request reaches production through Fly's proxy, which sets Fly-Client-IP.
config :siwa_server, :behind_fly_proxy, true
config :siwa_server, :scanner_tarpit_enabled, true

# The private port fly.toml names under [metrics]; Fly routes no public traffic to it.
config :siwa_server, :metrics_listener, ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 9091

# Do not print debug messages in production
config :logger, level: :info

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
