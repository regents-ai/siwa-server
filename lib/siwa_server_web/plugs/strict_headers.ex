defmodule SiwaServerWeb.Plugs.StrictHeaders do
  @moduledoc """
  Adds baseline browser security headers to every response from `siwa-server`
  (API JSON, plain-text discovery docs, static files, and error responses).
  """

  import Plug.Conn

  @headers [
    {"content-security-policy", "default-src 'none'; frame-ancestors 'none'"},
    {"x-content-type-options", "nosniff"},
    {"x-frame-options", "DENY"},
    {"referrer-policy", "no-referrer"}
  ]

  def init(opts), do: opts

  def call(conn, _opts) do
    Enum.reduce(@headers, conn, fn {name, value}, acc ->
      put_resp_header(acc, name, value)
    end)
  end
end
