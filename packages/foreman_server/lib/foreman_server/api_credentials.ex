defmodule ForemanServer.ApiCredentials do
  @moduledoc """
  Boot-time check of the two `/api` credentials: the operator token
  (`:api_bearer_token`, `FOREMAN_API_TOKEN`) and the optional restricted seat
  token (`:api_seat_token`, `FOREMAN_API_SEAT_TOKEN`).

  A seat token equal to the operator token would make the seat credential
  indistinguishable from the operator one, so the restriction would be a lie. The
  node refuses to boot with such a pair instead of quietly picking a role
  (`ForemanServer.Application.start/2` calls `validate!/0`).
  """

  @doc "Raises `ArgumentError` when both tokens are set (non-empty) and equal."
  @spec validate!() :: :ok
  def validate! do
    validate!(
      Application.get_env(:foreman_server, :api_bearer_token),
      Application.get_env(:foreman_server, :api_seat_token)
    )
  end

  @doc false
  @spec validate!(term(), term()) :: :ok
  def validate!(operator, seat)
      when is_binary(operator) and operator != "" and operator == seat do
    raise ArgumentError,
          "FOREMAN_API_SEAT_TOKEN must differ from FOREMAN_API_TOKEN: " <>
            "an identical seat token would grant the operator role. " <>
            "Set a distinct seat token or unset FOREMAN_API_SEAT_TOKEN."
  end

  def validate!(_operator, _seat), do: :ok
end
