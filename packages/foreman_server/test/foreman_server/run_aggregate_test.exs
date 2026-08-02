defmodule ForemanServer.RunAggregateTest do
  use ExUnit.Case

  alias ForemanServer.{Aggregate, EventStore}
  alias ForemanServer.Aggregates.Run
  alias ForemanServer.Aggregates.Run.State, as: RunState

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-run-aggregate-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :event_log_path, Path.join(tmp_dir, "events.term.log"))

    on_exit(fn ->
      Application.stop(:foreman_server)
      Application.delete_env(:foreman_server, :event_log_path)
      File.rm_rf!(tmp_dir)
      Application.start(:foreman_server)
    end)

    assert :ok = Application.start(:foreman_server)
    :ok
  end

  test "run aggregate replays events into typed State" do
    run_id = "run-typed-state"
    project_id = "project-typed-state"
    phase_id = "developer"

    assert Run.initial_state() ==
             %RunState{
               exists?: false,
               project_id: nil,
               phase_id: nil,
               run_id: nil,
               status: nil,
               terminal?: nil,
               attempt: nil,
               started_at: nil,
               completed_at: nil,
               failed_at: nil,
               cancelled_at: nil,
               last_event_version: nil
             }

    assert {:ok, start_spec} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 phase_id: phase_id,
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, start_event} = EventStore.append(start_spec)
    started_state = Run.apply_event(Run.initial_state(), start_event)

    assert {:ok, complete_spec} =
             Run.handle_command(started_state, %{
               type: "run.complete",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 completed_at: "2026-08-01T00:05:00Z"
               }
             })

    assert {:ok, complete_event} = EventStore.append(complete_spec)
    expected_state = Run.apply_event(started_state, complete_event)
    replayed_state = fold_events_for("run:#{run_id}")

    assert replayed_state == expected_state
    assert match?(%RunState{}, replayed_state)
    assert replayed_state.exists?
    assert replayed_state.project_id == project_id
    assert replayed_state.phase_id == phase_id
    assert replayed_state.run_id == run_id
    assert replayed_state.status == "completed"
    assert replayed_state.terminal?
    assert replayed_state.attempt == 1
    assert replayed_state.started_at == "2026-08-01T00:00:00Z"
    assert replayed_state.completed_at == "2026-08-01T00:05:00Z"
    assert replayed_state.failed_at == nil
    assert replayed_state.cancelled_at == nil
    assert replayed_state.last_event_version == nil
  end

  test "run.complete on terminal run emits RunAlreadyCompleted and leaves state unchanged" do
    run_id = "run-complete-idempotent"
    project_id = "project-complete-idempotent"

    assert {:ok, start_spec} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 phase_id: "developer",
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, _start_event} = EventStore.append(start_spec)

    assert {:ok, first_complete_spec} =
             Aggregate.decide(Run, "run:#{run_id}", "run.complete", %{
               run_id: run_id,
               project_id: project_id,
               completed_at: "2026-08-01T00:01:00Z"
             })

    assert first_complete_spec.event_type == "RunCompleted"
    assert {:ok, _first_complete_event} = EventStore.append(first_complete_spec)
    state_after_complete = fold_events_for("run:#{run_id}")

    assert {:ok, second_complete_spec} =
             Aggregate.decide(Run, "run:#{run_id}", "run.complete", %{
               run_id: run_id,
               project_id: project_id
             })

    assert second_complete_spec.event_type == "RunAlreadyCompleted"
    assert second_complete_spec.type == "RunAlreadyCompleted"
    assert second_complete_spec.source == "Run"
    assert second_complete_spec.payload == %{run_id: run_id}
    assert {:ok, _second_complete_event} = EventStore.append(second_complete_spec)

    assert fold_events_for("run:#{run_id}") == state_after_complete
  end

  test "run.cancel cancels an active run" do
    run_id = "run-cancel-active"
    project_id = "project-cancel-active"

    assert {:ok, start_spec} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 phase_id: "developer",
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, _start_event} = EventStore.append(start_spec)

    assert {:ok, cancel_spec} =
             Aggregate.decide(Run, "run:#{run_id}", "run.cancel", %{
               run_id: run_id,
               project_id: project_id,
               cancelled_at: "2026-08-01T00:02:00Z"
             })

    assert cancel_spec.event_type == "RunCancelled"
    assert {:ok, _cancel_event} = EventStore.append(cancel_spec)

    state = fold_events_for("run:#{run_id}")

    assert state.terminal? == true
    assert state.status == "cancelled"
    assert state.cancelled_at == "2026-08-01T00:02:00Z"
    assert state.project_id == project_id
  end

  test "run.handle_command/2 rejects commands missing required keys" do
    started_state =
      Run.apply_event(Run.initial_state(), %{
        type: "RunStarted",
        payload: %{run_id: "run-missing", project_id: "project-missing", phase_id: "developer"}
      })

    assert {:error, {:missing_or_invalid, :run_id}} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{project_id: "project-missing"}
             })

    assert {:error, {:missing_or_invalid, :project_id}} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{run_id: "run-missing"}
             })

    assert {:error, {:missing_or_invalid, :run_id}} =
             Run.handle_command(started_state, %{
               type: "run.complete",
               payload: %{project_id: "project-missing"}
             })

    assert {:error, {:missing_or_invalid, :project_id}} =
             Run.handle_command(started_state, %{
               type: "run.complete",
               payload: %{run_id: "run-missing"}
             })

    assert {:error, {:missing_or_invalid, :project_id}} =
             Run.handle_command(started_state, %{
               type: "run.fail",
               payload: %{run_id: "run-missing"}
             })

    assert {:error, {:missing_or_invalid, :project_id}} =
             Run.handle_command(started_state, %{
               type: "run.cancel",
               payload: %{run_id: "run-missing"}
             })
  end

  test "run aggregate restores typed state via Aggregate.load/2 after a run.start + run.complete sequence" do
    run_id = "run-load-restart-#{System.unique_integer([:positive])}"
    project_id = "proj-load-#{System.unique_integer([:positive])}"
    stream_id = "run:#{run_id}"

    assert {:ok, %{event: start_event}} =
             ForemanServer.CommandRouter.handle(%{
               command_type: "run.start",
               command_id: "cmd-load-start-#{run_id}",
               payload: %{run_id: run_id, project_id: project_id, phase_id: "phase-x"}
             })

    assert start_event.stream_id == stream_id
    assert start_event.event_type == "RunStarted"

    assert {:ok, %{event: complete_event}} =
             ForemanServer.CommandRouter.handle(%{
               command_type: "run.complete",
               command_id: "cmd-load-complete-#{run_id}",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 completed_at: "2026-08-01T00:05:00Z"
               }
             })

    assert complete_event.stream_id == stream_id
    assert complete_event.event_type == "RunCompleted"

    assert :ok = Application.stop(:foreman_server)
    assert :ok = Application.start(:foreman_server)
    {state, version} = ForemanServer.Aggregate.load(ForemanServer.Aggregates.Run, stream_id)

    assert match?(%ForemanServer.Aggregates.Run.State{}, state)
    assert state.exists?
    assert state.run_id == run_id
    assert state.project_id == project_id
    assert state.status == "completed"
    assert state.terminal?
    assert state.completed_at == "2026-08-01T00:05:00Z"
    assert state.failed_at == nil
    assert state.cancelled_at == nil
    assert version == 2
  end

  test "run aggregate restores non-terminal state via Aggregate.load/2 after only run.start" do
    run_id = "run-load-active-#{System.unique_integer([:positive])}"
    project_id = "proj-load-active-#{System.unique_integer([:positive])}"
    stream_id = "run:#{run_id}"

    assert {:ok, %{event: start_event}} =
             ForemanServer.CommandRouter.handle(%{
               command_type: "run.start",
               command_id: "cmd-load-active-#{run_id}",
               payload: %{run_id: run_id, project_id: project_id, phase_id: "phase-y"}
             })

    assert start_event.stream_id == stream_id
    assert start_event.event_type == "RunStarted"

    assert :ok = Application.stop(:foreman_server)
    assert :ok = Application.start(:foreman_server)
    {state, version} = ForemanServer.Aggregate.load(ForemanServer.Aggregates.Run, stream_id)

    assert match?(%ForemanServer.Aggregates.Run.State{}, state)
    assert state.exists?
    assert state.status == "in_progress"
    assert state.terminal? == false
    assert state.completed_at == nil
    assert state.failed_at == nil
    assert state.cancelled_at == nil
    assert version == 1
  end

  test "optimistic concurrency conflict on EventStore.append returns {:error, {:conflict, ...}}" do
    run_id = "run-concurrency-#{System.unique_integer([:positive])}"
    project_id = "proj-concurrency-#{System.unique_integer([:positive])}"

    assert {:ok, first_spec} =
             Run.handle_command(Run.initial_state(), %{
               type: "run.start",
               payload: %{
                 run_id: run_id,
                 project_id: project_id,
                 phase_id: "developer",
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, first_event} = EventStore.append(first_spec)

    started_state = Run.apply_event(Run.initial_state(), first_event)

    assert {:ok, second_spec} =
             Run.handle_command(started_state, %{
               type: "run.update",
               payload: %{run_id: run_id, project_id: project_id, title: "first"}
             })

    stale_spec = Map.put(second_spec, :expected_stream_version, 0)
    assert {:error, {:conflict, [expected: 0, actual: 1]}} = EventStore.append(stale_spec)

    assert {:error, {:conflict, [expected: 99, actual: 1]}} =
             EventStore.append(%{stale_spec | expected_stream_version: 99})
  end

  defp fold_events_for("run:" <> _ = stream) do
    EventStore.all()
    |> Enum.filter(fn event -> event.stream_id == stream end)
    |> Enum.sort_by(& &1.stream_version)
    |> Enum.reduce(Run.initial_state(), fn event, state ->
      Run.apply_event(state, event)
    end)
  end
end
