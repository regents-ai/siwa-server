defmodule SiwaDemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :siwa_demo

  plug SiwaDemoWeb.Plugs.StrictHeaders

  plug Plug.Static,
    at: "/",
    from: :siwa_demo,
    cache_control_for_etags: "public, max-age=86400",
    only:
      ~w(site.css og-image.jpg og-fc.jpg og-square.jpg splash.png apple-touch-icon.png apple-touch-icon-precomposed.png)

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug SiwaDemoWeb.Router
end
