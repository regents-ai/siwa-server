import Config

pg_username = System.get_env("PGUSER") || System.get_env("USER") || "postgres"
pg_password = System.get_env("PGPASSWORD")
pg_hostname = System.get_env("PGHOST") || "localhost"
database_url = System.get_env("DATABASE_URL")

config :siwa_server,
       SiwaServer.Repo,
       if(is_binary(database_url) and String.trim(database_url) != "",
         do: [
           url: database_url,
           pool: Ecto.Adapters.SQL.Sandbox,
           pool_size: 10
         ],
         else: [
           username: pg_username,
           password: pg_password,
           hostname: pg_hostname,
           database: "siwa_server_test",
           pool: Ecto.Adapters.SQL.Sandbox,
           pool_size: 10
         ]
       )

config :siwa_server, SiwaServerWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "test-secret-key-base-0123456789abcdef0123456789abcdef0123456789abcdef",
  server: false

config :siwa_server, Oban, testing: :manual
config :siwa_server, :telemetry_buffer_mode, :sync

config :siwa_server, :siwa,
  receipt_secret: "0123456789abcdef0123456789abcdef",
  activity_readers: %{"regents" => "siwa-test-regents-activity-read-key-0001"},
  keystore_password: "test-keystore-password"

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
