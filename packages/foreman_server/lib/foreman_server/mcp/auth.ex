defmodule ForemanServer.MCP.Auth do
  @moduledoc """
  Shared bearer-token verifier for both MCP transports (HTTP and stdio).

  Verifies bearer tokens from the `Authorization: Bearer <token>` header
  using constant-time comparison (`Plug.Crypto.secure_compare/2`) to resist
  timing attacks.

  ## Behaviour

  Only the **operator** token (`:api_bearer_token`, `FOREMAN_API_OPERATOR_TOKEN`) is ever
  accepted. The restricted seat token (`:api_seat_token`) is NOT accepted on MCP, so
  a seat can never reach the operator-only commands (`merge_approve`, `run.pr.merge`,
  `run.pr.waive_evidence`, ...) through an MCP tool.

  - **Token configured, matches** → `:ok`
  - **Token configured, absent or does not match** → `{:error, :invalid_token}`
    (a configured token is ALWAYS required, `allow_insecure_local` never weakens it)
  - **No token configured, `allow_insecure_local: true`** → `:ok` (local dev mode)
  - **No token configured, `allow_insecure_local: false`** → `{:error, :no_token_configured}`

  This is the same rule `ForemanServerWeb.Plugs.BearerAuth` applies to `/api`.

  ## Security guarantees

  - Token comparison is constant-time (`secure_compare`) to resist timing attacks.
  - Neither the bearer token nor tool-call arguments are ever emitted to
    `Logger` or `Telemetry` metadata, protecting them from log injection
    and log-file exposure.
  """

  # -------------------------------------------------------------------
  # Public API
  # -------------------------------------------------------------------

  @doc """
  Verify a raw bearer token string (e.g. from an `Authorization` header).

  Returns `:ok` if the token matches the configured operator token, or when no
  token is configured and `allow_insecure_local` is `true`; `{:error, reason}`
  otherwise. A configured token is required even in insecure-local mode.
  """
  @spec verify_token(String.t() | nil) :: :ok | {:error, :invalid_token | :no_token_configured}
  def verify_token(token) when is_nil(token) or is_binary(token) do
    case Application.get_env(:foreman_server, :api_bearer_token) do
      expected when is_binary(expected) and expected != "" ->
        if is_binary(token) and Plug.Crypto.secure_compare(token, expected) do
          :ok
        else
          {:error, :invalid_token}
        end

      _unset ->
        if insecure_local?(), do: :ok, else: {:error, :no_token_configured}
    end
  end

  @doc """
  Verify a bearer token and log the tool name on failure.

  The tool name is logged at `:debug` level on auth failure.  Neither the
  bearer token nor the `args` map are ever included in any log or telemetry
  event.
  """
  @spec verify_request(String.t() | nil, String.t(), map()) ::
          :ok | {:error, :invalid_token | :no_token_configured}
  def verify_request(token, tool_name, args)
      when is_binary(tool_name) and is_map(args) do
    case verify_token(token) do
      :ok ->
        :ok

      {:error, _} = error ->
        require Logger
        Logger.debug(fn -> "MCP.Auth: authentication failed for tool #{tool_name}" end)
        error
    end
  end

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    token = bearer_token(conn)

    case verify_token(token) do
      :ok ->
        conn

      {:error, _reason} ->
        conn
        |> Plug.Conn.put_status(:unauthorized)
        |> Phoenix.Controller.json(%{error: "unauthorized"})
        |> Plug.Conn.halt()
    end
  end

  # -------------------------------------------------------------------
  # Private helpers
  # -------------------------------------------------------------------

  defp insecure_local? do
    Keyword.get(
      Application.get_env(:foreman_server, :mcp, []),
      :allow_insecure_local,
      false
    ) === true
  end

  defp bearer_token(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      ["bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end
end
