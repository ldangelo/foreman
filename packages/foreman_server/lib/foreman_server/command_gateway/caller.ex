defmodule ForemanServer.CommandGateway.Caller do
  @moduledoc """
  Who is asking `ForemanServer.CommandGateway.dispatch_operator/3`: the authenticated role
  of the credential behind the request.

    * `:operator` - may send every operator command.
    * `:seat` - a restricted agent credential; the gateway refuses every command type outside
      `ForemanServer.CommandGateway.seat_command_types/0` with `{:error, {:operator_only, type}}`
      before anything is dispatched.

  There is no default caller: every `dispatch_operator` call names one. The HTTP path builds it
  from the role `ForemanServerWeb.Plugs.BearerAuth` resolved (`from_role/1`); an absent or
  unknown role gives `:error`, never an operator.
  """

  @enforce_keys [:role]
  defstruct [:role]

  @type role :: :operator | :seat
  @type t :: %__MODULE__{role: role()}

  @doc "The full-access caller."
  @spec operator() :: t()
  def operator, do: %__MODULE__{role: :operator}

  @doc "The restricted caller."
  @spec seat() :: t()
  def seat, do: %__MODULE__{role: :seat}

  @doc """
  The caller for a resolved API role. Anything but `:operator` or `:seat` (including a role
  that was never assigned) is `:error`.
  """
  @spec from_role(term()) :: {:ok, t()} | :error
  def from_role(:operator), do: {:ok, operator()}
  def from_role(:seat), do: {:ok, seat()}
  def from_role(_unknown), do: :error
end
