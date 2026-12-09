defmodule SiwaServerWeb.StripeWebhookController do
  @moduledoc """
  Takes Stripe's notices (`POST /api/stripe/webhook`): checks the signature
  over the body as received, records the notice once and queues what acts on
  it (`SiwaServer.Billing.Notice`), and answers at once. A notice Stripe sends
  again is answered the same and does nothing.
  """

  use SiwaServerWeb, :controller

  alias SiwaServer.Billing.{Notice, WebhookQuarantine}
  alias SiwaServer.RateLimiter
  alias SiwaServerWeb.ErrorJSON
  alias SiwaServerWeb.Plugs.RateLimit

  def notice(conn, _params) do
    raw_body = conn.private[:raw_body]
    headers = get_req_header(conn, "stripe-signature")
    now = System.os_time(:second)

    signed =
      Notice.verify(
        raw_body,
        headers,
        conn.assigns.stripe.webhook_secret,
        now
      )

    case signed do
      :ok ->
        {:ok, _outcome} = Notice.record(conn.body_params)
        json(conn, %{"code" => "notice_received"})

      :error ->
        if RateLimiter.check(:siwa_webhook_quarantine, RateLimit.client_ip(conn)) == :ok do
          _ = WebhookQuarantine.quarantine("stripe", raw_body, headers, now: now)
        end

        conn
        |> put_status(:bad_request)
        |> json(
          ErrorJSON.refusal(
            conn,
            "stripe_signature_invalid",
            "the Stripe-Signature header does not sign this body"
          )
        )
    end
  end
end
