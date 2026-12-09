defmodule ForemanServer.Aggregates.TaskTest do
  use ExUnit.Case, async: true

  alias ForemanServer.Aggregates.Task
  alias ForemanServer.Aggregates.Task.State

  describe "initial_state/0" do
    test "returns a non-existent state" do
      state = Task.initial_state()
      assert state.exists? == false
      assert state.task_id == nil
      assert state.status == nil
      assert state.run_id == nil
      assert state.approval_id == nil
    end
  end

  describe "handle_command/2 — task.create" do
    test "emits TaskCreated with task_id and project_id" do
      state = Task.initial_state()

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.create",
                 payload: %{task_id: "t-1", project_id: "p-1"}
               })

      assert event_spec.event_type == "TaskCreated"
      assert event_spec.payload.task_id == "t-1"
      assert event_spec.payload.project_id == "p-1"
      assert event_spec.stream_id == "task:t-1"
    end
  end

  describe "handle_command/2 — task.approve" do
    test "emits TaskApproved with required fields" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "open"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.approve",
                 payload: %{
                   task_id: "t-1",
                   approval_id: "approval-abc",
                   approved_by: "alice",
                   approved_at: "2026-01-01T00:00:00Z",
                   run_id: "run-xyz",
                   workflow_snapshot: %{run_id: "run-xyz", phases: []}
                 }
               })

      assert event_spec.event_type == "TaskApproved"
      assert event_spec.payload.task_id == "t-1"
      assert event_spec.payload.run_id == "run-xyz"
      assert event_spec.payload.approval_id == "approval-abc"
    end

    test "rejects approval when task does not exist" do
      state = Task.initial_state()

      assert {:error, {:not_found, :task, "t-missing"}} =
               Task.handle_command(state, %{
                 type: "task.approve",
                 payload: %{
                   task_id: "t-missing",
                   approval_id: "approval-abc",
                   approved_by: "alice",
                   approved_at: "2026-01-01T00:00:00Z",
                   run_id: "run-xyz",
                   workflow_snapshot: %{run_id: "run-xyz", phases: []}
                 }
               })
    end

    test "rejects approval when approved_by is missing" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "open"
      }

      assert {:error, {:missing_or_invalid, :approved_by, nil}} =
               Task.handle_command(state, %{
                 type: "task.approve",
                 payload: %{
                   task_id: "t-1",
                   approval_id: "approval-abc",
                   approved_at: "2026-01-01T00:00:00Z",
                   run_id: "run-xyz",
                   workflow_snapshot: %{run_id: "run-xyz", phases: []}
                 }
               })
    end

    test "rejects approval when workflow_snapshot is empty" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "open"
      }

      assert {:error, {:missing_or_invalid, :workflow_snapshot, %{}}} =
               Task.handle_command(state, %{
                 type: "task.approve",
                 payload: %{
                   task_id: "t-1",
                   approval_id: "approval-abc",
                   approved_by: "alice",
                   approved_at: "2026-01-01T00:00:00Z",
                   run_id: "run-xyz",
                   workflow_snapshot: %{}
                 }
               })
    end
  end

  describe "handle_command/2 — task.dispatch" do
    test "emits TaskDispatched when status is ready and approval + run are bound" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "ready",
          run_id: "run-xyz",
          approval_id: "approval-abc"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })

      assert event_spec.event_type == "TaskDispatched"
      assert event_spec.payload.run_id == "run-xyz"
      assert event_spec.payload.approval_id == "approval-abc"
    end

    test "rejects dispatch when task does not exist" do
      state = Task.initial_state()

      assert {:error, {:not_found, :task, "t-missing"}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-missing"}
               })
    end

    test "rejects dispatch when status is not ready" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "open",
          run_id: "run-xyz",
          approval_id: "approval-abc"
      }

      assert {:error, {:task_not_dispatchable, "open", "run-xyz", "approval-abc"}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects dispatch when approval_id is nil even if status is ready" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "ready",
          run_id: "run-xyz",
          approval_id: nil
      }

      assert {:error, {:task_not_dispatchable, "ready", "run-xyz", nil}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects dispatch when run_id is nil even if status is ready" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "ready",
          run_id: nil,
          approval_id: "approval-abc"
      }

      assert {:error, {:task_not_dispatchable, "ready", nil, "approval-abc"}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects dispatch when task is already in_progress" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress",
          run_id: "run-xyz",
          approval_id: "approval-abc"
      }

      assert {:error, {:task_not_dispatchable, "in_progress", "run-xyz", "approval-abc"}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects dispatch when task is closed" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "closed",
          run_id: "run-xyz",
          approval_id: "approval-abc"
      }

      assert {:error, {:task_not_dispatchable, "closed", "run-xyz", "approval-abc"}} =
               Task.handle_command(state, %{
                 type: "task.dispatch",
                 payload: %{task_id: "t-1"}
               })
    end
  end

  describe "handle_command/2 — task.execution_complete" do
    test "emits TaskExecutionCompleted when status is in_progress" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress",
          run_id: "run-xyz"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.execution_complete",
                 payload: %{task_id: "t-1"}
               })

      assert event_spec.event_type == "TaskExecutionCompleted"
      assert event_spec.payload.run_id == "run-xyz"
    end

    test "rejects execution_complete when status is ready" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "ready",
          run_id: "run-xyz"
      }

      assert {:error, {:task_not_executing, "ready"}} =
               Task.handle_command(state, %{
                 type: "task.execution_complete",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects execution_complete when task is closed" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "closed",
          run_id: "run-xyz"
      }

      assert {:error, {:task_not_executing, "closed"}} =
               Task.handle_command(state, %{
                 type: "task.execution_complete",
                 payload: %{task_id: "t-1"}
               })
    end
  end

  describe "handle_command/2 — task.execution_fail" do
    test "emits TaskExecutionFailed when status is in_progress" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress",
          run_id: "run-xyz"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.execution_fail",
                 payload: %{task_id: "t-1", reason: "boom"}
               })

      assert event_spec.event_type == "TaskExecutionFailed"
      assert event_spec.payload.reason == "boom"
    end

    test "rejects execution_fail when status is ready" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "ready",
          run_id: "run-xyz"
      }

      assert {:error, {:task_not_executing, "ready"}} =
               Task.handle_command(state, %{
                 type: "task.execution_fail",
                 payload: %{task_id: "t-1", reason: "boom"}
               })
    end
  end

  describe "handle_command/2 — task.run_terminated" do
    test "emits TaskRunTerminated when run matches bound run" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress",
          run_id: "run-xyz"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.run_terminated",
                 payload: %{
                   task_id: "t-1",
                   run_id: "run-xyz",
                   reason: "run_cancelled"
                 }
               })

      assert event_spec.event_type == "TaskRunTerminated"
      assert event_spec.payload.run_id == "run-xyz"
      assert event_spec.payload.reason == "run_cancelled"
    end

    test "rejects when task is not in_progress" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "open",
          run_id: "run-xyz"
      }

      assert {:error, {:task_not_in_progress, "open"}} =
               Task.handle_command(state, %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1", run_id: "run-xyz"}
               })
    end

    test "rejects when run_id does not match bound run" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress",
          run_id: "run-xyz"
      }

      assert {:error, {:run_id_mismatch, "run-xyz", "run-other"}} =
               Task.handle_command(state, %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1", run_id: "run-other"}
               })
    end

    test "rejects when run_id is missing" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          status: "in_progress"
      }

      assert {:error, {:missing_or_invalid, :run_id}} =
               Task.handle_command(state, %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1"}
               })
    end

    test "carries a cancelled outcome into the event and keeps the operator's reason" do
      assert {:ok, event_spec} =
               Task.handle_command(in_progress("run-xyz"), %{
                 type: "task.run_terminated",
                 payload: %{
                   task_id: "t-1",
                   run_id: "run-xyz",
                   reason: "superseded by t-2",
                   outcome: "cancelled"
                 }
               })

      assert event_spec.payload.outcome == "cancelled"
      assert event_spec.payload.reason == "superseded by t-2"
    end

    test "adds no outcome key when the command names none" do
      assert {:ok, event_spec} =
               Task.handle_command(in_progress("run-xyz"), %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1", run_id: "run-xyz", reason: "run_failed"}
               })

      refute Map.has_key?(event_spec.payload, :outcome)
    end

    test "rejects an outcome outside the closed set" do
      # A completed or failed run is settled by its executor, so only a cancel names an outcome.
      for outcome <- ["completed", "failed", "", :cancelled] do
        assert {:error, {:invalid_run_outcome, ^outcome}} =
                 Task.handle_command(in_progress("run-xyz"), %{
                   type: "task.run_terminated",
                   payload: %{task_id: "t-1", run_id: "run-xyz", outcome: outcome}
                 })
      end
    end

    test "refuses a cancelled acknowledgement of an earlier run once the task is bound to a newer one" do
      # `task.retry` and a fresh approval re-bound the task: the old run's cancel must not fail the new run.
      assert {:error, {:run_id_mismatch, "run-2", "run-1"}} =
               Task.handle_command(in_progress("run-2"), %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1", run_id: "run-1", outcome: "cancelled"}
               })
    end
  end

  describe "apply_event/2 — TaskRunTerminated" do
    test "an acknowledgement without an outcome leaves the task in_progress" do
      state =
        Task.apply_event(in_progress("run-xyz"), terminated("run-xyz", %{reason: "run_failed"}))

      assert state.status == "in_progress"
      assert state.failure_reason == nil
      assert state.acknowledged_run_id == "run-xyz"
      assert state.run_terminal_reason == "run_failed"
    end

    test "a cancelled outcome settles the task to failed and still acknowledges the run" do
      state =
        Task.apply_event(
          in_progress("run-xyz"),
          terminated("run-xyz", %{reason: "superseded by t-2", outcome: "cancelled"})
        )

      assert state.status == "failed"
      assert state.failure_reason == "run_cancelled"
      assert state.run_id == "run-xyz"
      assert state.acknowledged_run_id == "run-xyz"
      assert state.run_terminal_reason == "superseded by t-2"
    end

    test "an event for a run the task is not bound to changes nothing" do
      state = in_progress("run-2")

      assert Task.apply_event(state, terminated("run-1", %{outcome: "cancelled"})) == state
    end
  end

  describe "a task settled by a cancelled run" do
    setup do
      settled =
        Task.apply_event(in_progress("run-xyz"), terminated("run-xyz", %{outcome: "cancelled"}))

      {:ok, settled: settled}
    end

    test "task.retry accepts it and returns it to open", %{settled: settled} do
      assert {:ok, %{event_type: "TaskRetried"} = retried} =
               Task.handle_command(settled, %{
                 type: "task.retry",
                 payload: %{task_id: "t-1", acknowledged_run_id: "run-xyz", reason: "again"}
               })

      reopened = Task.apply_event(settled, retried)

      assert reopened.status == "open"
      assert reopened.run_id == nil
      assert reopened.acknowledged_run_id == nil
      assert reopened.failure_reason == nil
    end

    test "a second acknowledgement is refused: the task is no longer in_progress", %{
      settled: settled
    } do
      assert {:error, {:task_not_in_progress, "failed"}} =
               Task.handle_command(settled, %{
                 type: "task.run_terminated",
                 payload: %{task_id: "t-1", run_id: "run-xyz", outcome: "cancelled"}
               })
    end
  end

  describe "handle_command/2 — task.retry" do
    test "emits TaskRetried when payload carries gateway-attested run evidence" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: "run-xyz",
          status: "in_progress"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{
                   task_id: "t-1",
                   acknowledged_run_id: "run-xyz",
                   reason: "remediation"
                 }
               })

      assert event_spec.event_type == "TaskRetried"
      assert event_spec.payload.previous_run_id == "run-xyz"
      assert event_spec.payload.reason == "remediation"
    end

    test "rejects when payload has no gateway-attested run evidence" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: "run-xyz",
          status: "in_progress"
      }

      assert {:error, {:missing_or_invalid, :acknowledged_run_id}} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{task_id: "t-1"}
               })
    end

    test "rejects when attested run_id does not match bound run" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: "run-xyz",
          status: "in_progress"
      }

      assert {:error, {:run_id_mismatch, "run-xyz", "run-other"}} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{
                   task_id: "t-1",
                   acknowledged_run_id: "run-other"
                 }
               })
    end

    test "rejects when no run is bound" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: nil
      }

      assert {:error, {:run_id_mismatch, nil, "run-xyz"}} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{
                   task_id: "t-1",
                   acknowledged_run_id: "run-xyz"
                 }
               })
    end

    test "rejects when task is not in_progress" do
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: "run-xyz",
          status: "open"
      }

      assert {:error, {:task_not_retriable, "open"}} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{
                   task_id: "t-1",
                   acknowledged_run_id: "run-xyz"
                 }
               })
    end

    test "accepts the post-invariant failed state (task flipped to failed by emit_phase_failure)" do
      # The `RunExecutor.emit_phase_failure/4` invariant dispatches
      # `run.fail` BEFORE `task.execution_fail`, so a phase timeout
      # leaves the task in `failed` with the run terminal. The retry
      # path is the remediation for that exact state — a stale
      # `require_in_progress` precondition would block it.
      state = %State{
        Task.initial_state()
        | exists?: true,
          task_id: "t-1",
          run_id: "run-xyz",
          status: "failed"
      }

      assert {:ok, event_spec} =
               Task.handle_command(state, %{
                 type: "task.retry",
                 payload: %{
                   task_id: "t-1",
                   acknowledged_run_id: "run-xyz",
                   reason: "phase_timeout_recovery"
                 }
               })

      assert event_spec.event_type == "TaskRetried"
      assert event_spec.payload.previous_run_id == "run-xyz"
      assert event_spec.payload.reason == "phase_timeout_recovery"
    end
  end

  describe "handle_command/2 — task.update" do
    setup do
      state = Task.initial_state()

      %{
        task_id: "foreman-iv00",
        state: %{state | exists?: true, task_id: "foreman-iv00", status: "open"}
      }
    end

    test "accepts valid status update", %{state: state} do
      assert {:ok,
              %{event_type: "TaskUpdated", payload: %{task_id: "foreman-iv00", status: "closed"}}} =
               Task.handle_command(state, %{
                 type: "task.update",
                 payload: %{task_id: "foreman-iv00", status: "closed"}
               })
    end

    test "accepts valid priority update", %{state: state} do
      assert {:ok, %{event_type: "TaskUpdated", payload: %{task_id: "foreman-iv00", priority: 2}}} =
               Task.handle_command(state, %{
                 type: "task.update",
                 payload: %{task_id: "foreman-iv00", priority: 2}
               })
    end

    test "rejects invalid status", %{state: state} do
      assert {:error, {:invalid_task_status, "completed"}} ==
               Task.handle_command(state, %{
                 type: "task.update",
                 payload: %{task_id: "foreman-iv00", status: "completed"}
               })
    end

    test "rejects invalid priority", %{state: state} do
      assert {:error, {:invalid_task_priority, 99}} ==
               Task.handle_command(state, %{
                 type: "task.update",
                 payload: %{task_id: "foreman-iv00", priority: 99}
               })
    end

    test "rejects missing task_id" do
      assert {:error, {:missing_or_invalid, :task_id}} ==
               Task.handle_command(Task.initial_state(), %{
                 type: "task.update",
                 payload: %{}
               })
    end

    test "rejects status change on merged task", %{state: state} do
      merged_state = %{state | status: "merged"}

      assert {:error, {:invalid_task_transition, "merged", "open"}} ==
               Task.handle_command(merged_state, %{
                 type: "task.update",
                 payload: %{task_id: "foreman-iv00", status: "open"}
               })
    end
  end

  describe "handle_command/2 — unknown" do
    defmodule UnknownCommand do
      defstruct [:type, :payload]
    end

    test "returns unsupported_command error" do
      assert {:error, {:unsupported_command, ForemanServer.Aggregates.TaskTest.UnknownCommand}} ==
               Task.handle_command(Task.initial_state(), %UnknownCommand{type: "x", payload: %{}})
    end
  end

  defp in_progress(run_id) do
    %State{
      Task.initial_state()
      | exists?: true,
        task_id: "t-1",
        status: "in_progress",
        run_id: run_id
    }
  end

  defp terminated(run_id, extra) do
    %{
      event_type: "TaskRunTerminated",
      payload:
        Map.merge(
          %{task_id: "t-1", run_id: run_id, acknowledged_at: "2026-08-10T00:01:00Z"},
          extra
        )
    }
  end
end
