defmodule ForemanServer.ApiCredentials do
  @moduledoc """
  Boot-time check of the two `/api` credentials: the operator token
  (`:api_bearer_token`, `FOREMAN_API_OPERATOR_TOKEN`) and the optional restricted seat
  token (`:api_seat_token`, `FOREMAN_API_SEAT_TOKEN`).

  A seat token equal to the operator token would make the seat credential
  indistinguishable from the operator one, so the restriction would be a lie. The
  node refuses to boot with such a pair instead of quietly picking a role
  (`ForemanServer.Application.start/2` calls `validate!/0`).

  A seat token with no operator token AND `:api, allow_insecure_local: true` is refused
  too: with no operator token configured, `BearerAuth` lets every unauthenticated caller
  through as `:operator`, so the seat token would restrict nothing while looking like it
  does. (A seat token with no operator token and insecure-local off is accepted: `/api`
  then answers `401` to everything but the seat credential.)
  """

  @doc """
  Raises `ArgumentError` when both tokens are set (non-empty) and equal, or when a seat
  token is set with no operator token while `:api, allow_insecure_local` is `true`.
  """
  @spec validate!() :: :ok
  def validate! do
    validate!(
      Application.get_env(:foreman_server, :api_bearer_token),
      Application.get_env(:foreman_server, :api_seat_token),
      insecure_local?()
    )
  end

  @doc false
  @spec validate!(term(), term()) :: :ok
  def validate!(operator, seat), do: validate!(operator, seat, false)

  @doc false
  @spec validate!(term(), term(), boolean()) :: :ok
  def validate!(operator, seat, _insecure_local?)
      when is_binary(operator) and operator != "" and operator == seat do
    raise ArgumentError,
          "FOREMAN_API_SEAT_TOKEN must differ from FOREMAN_API_OPERATOR_TOKEN: " <>
            "an identical seat token would grant the operator role. " <>
            "Set a distinct seat token or unset FOREMAN_API_SEAT_TOKEN."
  end

  def validate!(operator, seat, true)
      when is_binary(seat) and seat != "" and not (is_binary(operator) and operator != "") do
    raise ArgumentError,
          "FOREMAN_API_SEAT_TOKEN is set but FOREMAN_API_OPERATOR_TOKEN is not, and " <>
            "FOREMAN_API_ALLOW_INSECURE_LOCAL is on: every unauthenticated caller would be " <>
            "the operator, so the seat token would restrict nothing. " <>
            "Set FOREMAN_API_OPERATOR_TOKEN, turn off allow_insecure_local, or unset FOREMAN_API_SEAT_TOKEN."
  end

  def validate!(_operator, _seat, _insecure_local?), do: :ok

  # Same reading as `ForemanServerWeb.Plugs.BearerAuth`: only the boolean `true` opens it.
  defp insecure_local? do
    case Application.get_env(:foreman_server, :api, []) do
      opts when is_list(opts) -> Keyword.get(opts, :allow_insecure_local, false) === true
      _ -> false
    end
  end
end
