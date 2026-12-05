defmodule ForemanServerWeb.Plugs.BearerAuth do
  @moduledoc """
  Bearer token authentication for the JSON API. Fails closed. Resolves the
  caller's role and assigns it as `conn.assigns.api_role`
  (`:operator | :seat`); `ForemanServerWeb.Plugs.SeatRoleGate` enforces it.

  Two credentials, both compared in constant time. The operator token is presented via
  `Authorization: Bearer <token>` or `?token=<token>` (narrow tooling only); the seat token
  ONLY via the `Authorization` header (a seat token in the query string is just a wrong
  token, with the same 401 body, so nothing reveals which credential matched):

    * **Operator** — `:foreman_server, :api_bearer_token`
      (`FOREMAN_API_OPERATOR_TOKEN` at runtime). Full API access: `:operator`.
    * **Seat** — `:foreman_server, :api_seat_token`
      (`FOREMAN_API_SEAT_TOKEN` at runtime), optional. A restricted agent
      credential: `:seat`. It never widens: with no operator token
      configured it still only ever authenticates as `:seat`. The operator
      token is checked first, so a seat token equal to the operator token
      resolves to `:operator` (and `ForemanServer.ApiCredentials` refuses to
      boot such a pair).

  Outcomes:

    * A configured token is presented → the matching role is assigned.
    * **Operator token configured (non-empty)**, nothing matches — the plug
      halts with `401` and `{"error":"unauthorized"}`.
    * **Operator token not configured**, nothing matches — the plug halts
      with `401` and a JSON body carrying a `detail` that says no token is
      configured, unless the operator explicitly opted in to
      unauthenticated local access with
      `config :foreman_server, :api, allow_insecure_local: true`
      (`FOREMAN_API_ALLOW_INSECURE_LOCAL=true` at runtime; on in
      `test.exs`, off in `config.exs` and `dev.exs`). Then the request is
      `:operator`. Only the boolean `true` opens the API; any other value,
      or a missing key, stays closed. The opt-in NEVER weakens a configured
      operator token: when it is set it is always required.

  This mirrors the other guarded surfaces:
  `ForemanServerWeb.Plugs.RequireAuthenticated` (browser/LiveView routes,
  no opt-in) and `ForemanServer.MCP.Auth` (MCP transport, operator token
  only, same insecure-local rule).
  """

  import Plug.Conn

  @no_token_detail "no API token is configured on the server " <>
                     "(set FOREMAN_API_OPERATOR_TOKEN, or allow_insecure_local for local development)"

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    operator = configured_token(:api_bearer_token)
    seat = configured_token(:api_seat_token)

    cond do
      operator != nil and token_matches?(conn, operator) ->
        assign(conn, :api_role, :operator)

      seat != nil and header_matches?(conn, seat) ->
        assign(conn, :api_role, :seat)

      operator == nil ->
        if insecure_local_allowed?() do
          assign(conn, :api_role, :operator)
        else
          unauthorized(conn, %{error: "unauthorized", detail: @no_token_detail})
        end

      true ->
        unauthorized(conn, %{error: "unauthorized"})
    end
  end

  defp configured_token(key) do
    case Application.get_env(:foreman_server, key) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end

  defp unauthorized(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(body))
    |> halt()
  end

  defp insecure_local_allowed? do
    case Application.get_env(:foreman_server, :api, []) do
      opts when is_list(opts) -> Keyword.get(opts, :allow_insecure_local, false) === true
      _ -> false
    end
  end

  defp token_matches?(conn, expected) do
    header_matches?(conn, expected) or secure_equal?(conn.query_params["token"], expected)
  end

  defp header_matches?(conn, expected), do: secure_equal?(extract_header_token(conn), expected)

  # Constant-time, like `MCP.Auth`. A non-binary candidate (absent header, or a
  # `?token[]=x` list/map) is simply not a match; `secure_compare/2` only takes
  # binaries.
  defp secure_equal?(candidate, expected) when is_binary(candidate),
    do: Plug.Crypto.secure_compare(candidate, expected)

  defp secure_equal?(_candidate, _expected), do: false

  defp extract_header_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      ["bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end
end
