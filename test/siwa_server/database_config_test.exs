defmodule SiwaServer.DatabaseConfigTest do
  use ExUnit.Case, async: true

  alias SiwaServer.DatabaseConfig

  test "enforces verify_peer TLS for non-flympg remote production Postgres hosts" do
    url = "postgres://app:secret@db.internal.example.com:5432/siwa_prod"

    for opts <- [
          DatabaseConfig.runtime_config!(url, []),
          DatabaseConfig.release_config!(url, [])
        ] do
      ssl = Keyword.fetch!(opts, :ssl)
      assert Keyword.get(ssl, :verify) == :verify_peer
      assert Keyword.get(ssl, :cacertfile) == CAStore.file_path()
      assert Keyword.get(ssl, :server_name_indication) == ~c"db.internal.example.com"
      assert is_list(Keyword.get(ssl, :customize_hostname_check))
    end
  end

  test "keeps Fly Managed Postgres pooled/direct rules and verify_peer TLS" do
    pooled = "postgres://app:secret@pgbouncer.abc123.flympg.net/siwa"
    runtime_opts = DatabaseConfig.runtime_config!(pooled, [])
    assert Keyword.get(runtime_opts, :pool_size) == 10
    assert Keyword.get(runtime_opts, :queue_target) == 100
    assert Keyword.get(runtime_opts, :queue_interval) == 2_000
    assert Keyword.get(runtime_opts, :prepare) == :unnamed
    assert Keyword.get(runtime_opts, :port) == 5432
    assert :inet6 in Keyword.get(runtime_opts, :socket_options)
    assert Keyword.get(Keyword.fetch!(runtime_opts, :ssl), :verify) == :verify_peer

    release_opts = DatabaseConfig.release_config!(pooled, [])
    assert String.contains?(Keyword.fetch!(release_opts, :url), "direct.abc123.flympg.net")
    assert Keyword.get(Keyword.fetch!(release_opts, :ssl), :verify) == :verify_peer
  end

  test "does not require TLS for local loopback hosts" do
    for url <- [
          "postgres://localhost/siwa_dev",
          "postgres://user:pass@127.0.0.1:5432/siwa_dev",
          "postgres://user:pass@[::1]:5432/siwa_dev"
        ] do
      refute Keyword.has_key?(DatabaseConfig.runtime_config!(url, []), :ssl)
      refute Keyword.has_key?(DatabaseConfig.release_config!(url, []), :ssl)
    end
  end

  test "runtime.exs requires MIGRATION_DATABASE_URL explicitly for prod migrate command" do
    source = File.read!(Path.expand("../../config/runtime.exs", __DIR__))
    assert source =~ ~s[migration_url = required_env.("MIGRATION_DATABASE_URL")]

    refute source =~
             ~s[env_value.("MIGRATION_DATABASE_URL", nil) || required_env.("DATABASE_URL")]
  end
end
