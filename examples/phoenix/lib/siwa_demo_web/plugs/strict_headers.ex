defmodule SiwaDemoWeb.Plugs.StrictHeaders do
  @moduledoc """
  Adds baseline browser security headers to every response from `siwa-demo`.
  Allows only the site's own stylesheet (`site.css`) and images while blocking
  scripts, frames, and MIME sniffing.
  """

  import Plug.Conn

  @headers [
    {"content-security-policy",
     "default-src 'none'; style-src 'self'; img-src 'self'; frame-ancestors 'none'"},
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
