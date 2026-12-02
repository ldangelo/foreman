defmodule ForemanServer.CommandGatewaySeatTypesTest do
  @moduledoc """
  The restricted `:seat` API role may send only `CommandGateway.seat_command_types/0`.
  Pins the list exactly and proves it stays inside the endpoint allowlist and clear of
  every operator-only command.
  """
  use ExUnit.Case, async: true

  alias ForemanServer.CommandGateway

  @seat_types ~w(task.create run.cancel run.pr.fix_ci run.pr.address_comments run.pr.resolve_conflicts)

  # Exact types that must never be seat-reachable.
  @forbidden_exact ~w(merge_approve run.pr.merge run.pr.waive_evidence run.pr.create run.reset
                      run.remove run.pause run.resume run.steer task.approve task.update
                      tool.approve tool.deny question.answer inbox.send)

  # Families that must never be seat-reachable.
  @forbidden_prefixes ~w(project. schedule. coordinator. thread.)

  test "the seat allowlist is exactly the five documented commands" do
    assert Enum.sort(CommandGateway.seat_command_types()) == Enum.sort(@seat_types)
    assert Enum.uniq(CommandGateway.seat_command_types()) == CommandGateway.seat_command_types()
  end

  test "every seat type is a POST /api/commands endpoint type" do
    assert CommandGateway.seat_command_types() -- CommandGateway.command_endpoint_types() == []
  end

  test "no operator-only command is in the seat allowlist" do
    seat = CommandGateway.seat_command_types()

    for type <- @forbidden_exact, do: refute(type in seat, type)

    for type <- seat, prefix <- @forbidden_prefixes do
      refute String.starts_with?(type, prefix), "#{type} starts with #{prefix}"
    end
  end

  test "the forbidden list is real: each exact entry is an operator command or a decision type" do
    known = CommandGateway.operator_types() ++ CommandGateway.decision_operator_types()

    for type <- @forbidden_exact,
        do: assert(type in known, "#{type} is not a known operator type")
  end
end
