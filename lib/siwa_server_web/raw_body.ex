defmodule SiwaServerWeb.RawBody do
  @moduledoc """
  The body reader `Plug.Parsers` reads JSON with (`SiwaServerWeb.Endpoint`).
  For the requests whose signature is over the bytes as sent, it also keeps the
  body exactly as received, in `conn.private.raw_body`: Stripe's notices
  (`SiwaServer.Billing.Notice.verify/4`) and an agent's hello card and workload
  grant requests, whose `content-digest` is signed
  (`SiwaServerWeb.HelloCardController`, `SiwaServerWeb.WorkloadGrantController`).
  Every other request is only read.

  Matches on `conn.path_info` (the same segment list `SiwaServerWeb.Router`
  routes on) so a trailing slash never skips raw-body capture, and accumulates
  bytes across chunked `{:more, chunk, conn}` reads.
  """

  @path_infos [
    ["api", "stripe", "webhook"],
    ["api", "shared", "siwa", "hello-card"],
    ["api", "shared", "siwa", "workload-grant"]
  ]

  @spec read_body(Plug.Conn.t(), keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(%Plug.Conn{path_info: path_info} = conn, opts) when path_info in @path_infos do
    case Plug.Conn.read_body(conn, opts) do
      {status, chunk, conn} when status in [:ok, :more] ->
        existing = Map.get(conn.private, :raw_body, "")
        {status, chunk, Plug.Conn.put_private(conn, :raw_body, existing <> chunk)}

      {:error, _reason} = error ->
        error
    end
  end

  def read_body(conn, opts), do: Plug.Conn.read_body(conn, opts)
end
