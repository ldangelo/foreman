defmodule ForemanServer.OperationsHelpersTest do
  use ExUnit.Case

  alias ForemanServer.{EventStore, Operations, ProjectionStore}

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-ops-helpers-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :event_log_path, Path.join(tmp_dir, "events.term.log"))
    assert :ok = Application.start(:foreman_server)

    on_exit(fn ->
      Application.stop(:foreman_server)
      Application.delete_env(:foreman_server, :event_log_path)
      File.rm_rf!(tmp_dir)
      Application.start(:foreman_server)
    end)

    :ok
  end

  test "Operations.Inspect.run_state/1 returns the projected run or nil" do
    run_id = "run-inspect"

    assert {:ok, event} =
             append_run_event("RunStarted", %{
               run_id: run_id,
               project_id: "project-inspect",
               task_id: "task-inspect",
               phase_order: ["build"]
             })

    assert {:ok, _projection} = ProjectionStore.rebuild([event])

    assert %{run_id: ^run_id, status: "in_progress", task_id: "task-inspect"} =
             Operations.Inspect.run_state(run_id)

    assert Operations.Inspect.run_state("missing-run") == nil
  end

  test "Operations.Inspect.list_active_runs/0 returns only active runs" do
    active_run_id = "run-active"
    completed_run_id = "run-completed"

    assert {:ok, _} =
             append_run_event("RunStarted", %{
               run_id: active_run_id,
               project_id: "project-ops",
               task_id: "task-active",
               phase_order: ["build"]
             })

    assert {:ok, _} =
             append_run_event("RunStarted", %{
               run_id: completed_run_id,
               project_id: "project-ops",
               task_id: "task-completed",
               phase_order: ["build"]
             })

    assert {:ok, _} =
             append_run_event("RunCompleted", %{
               run_id: completed_run_id,
               project_id: "project-ops",
               task_id: "task-completed"
             })

    assert [%{run_id: ^active_run_id, status: "in_progress"}] =
             Operations.Inspect.list_active_runs()
  end

  test "Operations.Manual.mark_recovered/1 dispatches recovery.detected and projects RecoveryDetected" do
    run_id = "run-recovery"

    assert {:ok, _} =
             append_run_event("RunStarted", %{
               run_id: run_id,
               task_id: "task-recovery",
               phase_order: ["build"]
             })

    assert {:ok, %{event: event}} = Operations.Manual.mark_recovered(run_id)

    assert event.event_type == "RecoveryDetected"

    assert Enum.any?(EventStore.stream("recovery:#{run_id}"), fn stored_event ->
             stored_event.event_type == "RecoveryDetected" and
               stored_event.payload.run_id == run_id
           end)

    assert Enum.any?(ProjectionStore.snapshot().recovery_events, fn recovery_event ->
             recovery_event.event_type == "RecoveryDetected" and recovery_event.run_id == run_id
           end)
  end

  test "Operations.Manual.force_complete/1 appends RunAlreadyCompleted on repeated manual completion" do
    run_id = "run-force-complete"
    project_id = "project-force-complete"

    assert {:ok, _} =
             append_run_event("RunStarted", %{
               run_id: run_id,
               project_id: project_id,
               task_id: "task-force-complete",
               phase_order: ["build"]
             })

    assert {:ok, _} =
             append_run_event("RunCompleted", %{
               run_id: run_id,
               project_id: project_id,
               task_id: "task-force-complete"
             })

    assert {:ok, %{event: first_event}} = Operations.Manual.force_complete(run_id)
    assert {:ok, %{event: second_event}} = Operations.Manual.force_complete(run_id)

    assert first_event.event_type == "RunAlreadyCompleted"
    assert second_event.event_type == "RunAlreadyCompleted"

    run_events = EventStore.stream("run:#{run_id}")

    assert Enum.count(run_events, &(&1.event_type == "RunAlreadyCompleted")) == 2
  end

  defp append_run_event(type, payload, occurred_at \\ DateTime.utc_now()) do
    EventStore.append(%{
      stream_id: "run:#{payload.run_id}",
      event_type: type,
      payload: payload,
      occurred_at: occurred_at,
      metadata: %{
        correlation_id: payload.run_id,
        idempotency_key: "#{type}:#{System.unique_integer([:positive])}"
      }
    })
  end
end
