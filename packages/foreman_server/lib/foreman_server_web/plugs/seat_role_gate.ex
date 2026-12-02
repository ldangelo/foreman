defmodule ForemanServerWeb.Plugs.SeatRoleGate do
  @moduledoc """
  The body-independent part of the `:seat` API role. Runs after
  `ForemanServerWeb.Plugs.BearerAuth`, which assigns `conn.assigns.api_role`.

    * `:operator` — no-op.
    * `:seat` — may `GET`/`HEAD` any `/api` route and `POST /api/commands`. Every other
      request halts with `403` `{"error":"role_forbidden","role":"seat","type":null}`.

  The plug never looks at a command's `type`: which commands a seat may send is decided by
  `ForemanServer.CommandGateway.dispatch_operator/3` for the `ForemanServer.CommandGateway.Caller`
  `ForemanServerWeb.CommandController` builds from the same role, so there is one rule, in the
  one place every command passes through.

  Any other role value (including none) is refused with the same 403: the gate never lets an
  unresolved role through.
  """

  import Plug.Conn

  @doc false
  def init(opts), do: opts

  @doc false
  def call(%Plug.Conn{assigns: %{api_role: :operator}} = conn, _opts), do: conn

  def call(%Plug.Conn{assigns: %{api_role: :seat}, method: method} = conn, _opts)
      when method in ["GET", "HEAD"],
      do: conn

  def call(
        %Plug.Conn{assigns: %{api_role: :seat}, method: "POST", path_info: ["api", "commands"]} =
          conn,
        _opts
      ),
      do: conn

  def call(conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, Jason.encode!(%{error: "role_forbidden", role: "seat", type: nil}))
    |> halt()
  end
end
