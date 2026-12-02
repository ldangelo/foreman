defmodule ForemanServer.CommandGatewayCallerTest do
  @moduledoc """
  The `:seat` scope lives in `CommandGateway.dispatch_operator/3`: a seat caller is refused
  `{:operator_only, type}` for every command outside `seat_command_types/0`, before anything is
  validated or dispatched. An operator caller is not restricted.
  """
  use ExUnit.Case, async: false

  alias ForemanServer.CommandGateway
  alias ForemanServer.CommandGateway.Caller
  alias ForemanServer.EventStore, as: Store

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp register_command(project_id) do
    %{
      command_id: unique_id("cmd"),
      aggregate_id: "project:#{project_id}",
      type: "project.register",
      payload: %{project_id: project_id, path: System.tmp_dir!()}
    }
  end

  describe "Caller" do
    test "role is mandatory" do
      assert_raise ArgumentError, fn -> struct!(Caller, []) end
    end

    test "from_role/1 knows exactly :operator and :seat" do
      assert Caller.from_role(:operator) == {:ok, %Caller{role: :operator}}
      assert Caller.from_role(:seat) == {:ok, %Caller{role: :seat}}

      for unknown <- [nil, :admin, "operator", "seat", %{}, :Operator] do
        assert Caller.from_role(unknown) == :error
      end
    end

    test "dispatch_operator/3 has no default caller: only a Caller struct is accepted" do
      refute function_exported?(CommandGateway, :dispatch_operator, 1)

      # `apply/3`: the point is the runtime refusal, not what the type checker says about the call.
      for not_a_caller <- [:operator, %{role: :operator}, nil, "operator", 5_000] do
        assert_raise FunctionClauseError, fn ->
          apply(CommandGateway, :dispatch_operator, [%{type: "run.cancel"}, not_a_caller])
        end
      end
    end
  end

  describe "seat caller" do
    test "is refused every operator-only command type with {:operator_only, type}" do
      refused =
        ~w(merge_approve run.pr.merge run.pr.waive_evidence run.pr.create run.reset run.remove
           run.pause run.resume run.steer task.approve task.update task.retry project.register
           project.update schedule.create coordinator.message thread.resolve tool.approve
           question.answer inbox.send no.such.command)

      for type <- refused do
        command = %{command_id: unique_id("cmd"), aggregate_id: "x:1", type: type, payload: %{}}

        assert CommandGateway.dispatch_operator(command, Caller.seat()) ==
                 {:error, {:operator_only, type}},
               type
      end
    end

    test "matches the type exactly: no trimming or case folding, string or atom keys" do
      for type <- [" run.cancel", "run.cancel ", "Run.Cancel", "RUN.CANCEL", "run.cancel\n"] do
        for command <- [%{type: type, payload: %{}}, %{"type" => type, "payload" => %{}}] do
          assert CommandGateway.dispatch_operator(command, Caller.seat()) ==
                   {:error, {:operator_only, type}}
        end
      end
    end

    test "a missing or non-string type is refused with a nil type" do
      for command <- [
            %{payload: %{}},
            %{type: nil},
            %{type: 5},
            %{type: ["run.cancel"]},
            %{type: %{"a" => 1}},
            %{"type" => :merge_approve}
          ] do
        assert CommandGateway.dispatch_operator(command, Caller.seat()) ==
                 {:error, {:operator_only, nil}}
      end
    end

    test "every seat-allowed type passes the scope (it fails later, on the empty envelope)" do
      for type <- CommandGateway.seat_command_types() do
        result = CommandGateway.dispatch_operator(%{type: type, payload: %{}}, Caller.seat())

        refute match?({:error, {:operator_only, _}}, result), type
        assert {:error, {:invalid_envelope, :missing_command_id}} = result
      end
    end

    test "task.create may not ask for auto_approve (the approval is operator-only)" do
      for payload <- [
            %{task_id: "t1", auto_approve: true},
            %{"task_id" => "t1", "auto_approve" => true},
            %{"task_id" => "t1", "auto_approve" => "true"}
          ] do
        for key <- [:payload, "payload"] do
          command = %{:command_id => "c1", "type" => "task.create"} |> Map.put(key, payload)

          assert CommandGateway.dispatch_operator(command, Caller.seat()) ==
                   {:error, {:operator_only, "task.approve"}}
        end
      end

      without = %{
        command_id: "c1",
        type: "task.create",
        payload: %{task_id: "t1", auto_approve: false}
      }

      refute match?(
               {:error, {:operator_only, _}},
               CommandGateway.dispatch_operator(without, Caller.seat())
             )
    end

    test "a refused seat command appends nothing; the operator's identical command does" do
      project_id = unique_id("seat-proj")
      stream = "project:#{project_id}"

      assert {:error, {:operator_only, "project.register"}} =
               CommandGateway.dispatch_operator(register_command(project_id), Caller.seat())

      assert {:error, :stream_not_found} = Store.read_stream_forward(stream, 0, 10)

      assert {:ok, _} =
               CommandGateway.dispatch_operator(register_command(project_id), Caller.operator())

      assert {:ok, [_ | _]} = Store.read_stream_forward(stream, 0, 10)
    end
  end

  describe "operator caller" do
    test "is not restricted: operator-only types reach validation" do
      for type <- ~w(merge_approve run.pr.merge run.pr.waive_evidence) do
        result = CommandGateway.dispatch_operator(%{type: type, payload: %{}}, Caller.operator())

        refute match?({:error, {:operator_only, _}}, result), type
        assert {:error, {:invalid_envelope, :missing_command_id}} = result
      end
    end
  end
end
