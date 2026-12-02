defmodule ForemanServer.OperatorOnlyGateTypesTest do
  @moduledoc """
  The merge gate's operator-only commands (`merge_approve`, `run.pr.merge`,
  `run.pr.waive_evidence`) must be unreachable from every agent-originated dispatch list,
  and an operator caller must never be built from a request-supplied value.
  """
  use ExUnit.Case, async: true

  alias ForemanServer.CommandGateway
  alias ForemanServer.CommandGateway.Caller
  alias ForemanServer.Coordinator.Dispatch

  @gate_types ~w(merge_approve run.pr.merge run.pr.waive_evidence)

  def reachable(list), do: Enum.filter(list, &(&1 in @gate_types))

  test "the coordinator's command list holds no gate type" do
    assert reachable(Dispatch.command_types()) == []
  end

  test "the seat's command list holds no gate type" do
    assert reachable(CommandGateway.seat_command_types()) == []
  end

  test "the check can fail: a gate type in a list is caught" do
    assert reachable(["task.create", "run.pr.merge"]) == ["run.pr.merge"]
  end

  test "an operator caller is never built from a request-supplied role" do
    for role <- ["operator", "OPERATOR", :admin, nil, %{role: :operator}, ["operator"], 1] do
      assert Caller.from_role(role) == :error
    end

    assert Caller.from_role(:operator) == {:ok, Caller.operator()}
    assert Caller.from_role(:seat) == {:ok, Caller.seat()}
  end
end
