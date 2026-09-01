defmodule ForemanServer.Aggregates.RunStackPrTest do
  use ExUnit.Case, async: true

  alias ForemanServer.Aggregates.Run

  test "run.stack_pr.record emits PhaseStackPrRecorded without overloading PrAssociated" do
    run_id = "run-stack-record"
    state = started_run_state(run_id)

    assert {:ok, event} =
             Run.handle_command(state, %{
               type: "run.stack_pr.record",
               payload: %{
                 run_id: run_id,
                 phase_id: "#{run_id}-p001",
                 phase_index: 1,
                 phase_name: "implement",
                 status: "created",
                 head_branch: "foreman/#{run_id}-stack/001-task",
                 head_sha: "abc123",
                 base_branch: "main",
                 pr_url: "https://github.com/acme/repo/pull/1",
                 pr_number: 1,
                 recorded_at: 1_700_000_000_000
               }
             })

    assert event.event_type == "PhaseStackPrRecorded"
    assert event.stream_id == "run:#{run_id}"
    assert event.payload.status == "created"
    assert event.payload.pr_url == "https://github.com/acme/repo/pull/1"
  end

  test "run.stack_pr.record validates status-specific payloads" do
    run_id = "run-stack-invalid"
    state = started_run_state(run_id)

    assert {:error, {:missing_or_invalid, :pr_url}} =
             Run.handle_command(state, %{
               type: "run.stack_pr.record",
               payload: %{
                 run_id: run_id,
                 phase_id: "#{run_id}-p001",
                 phase_index: 1,
                 phase_name: "implement",
                 status: "created",
                 head_branch: "foreman/#{run_id}-stack/001-task",
                 head_sha: "abc123",
                 base_branch: "main"
               }
             })

    assert {:error, {:invalid_stack_pr_status, "pending"}} =
             Run.handle_command(state, %{
               type: "run.stack_pr.record",
               payload: %{
                 run_id: run_id,
                 phase_id: "#{run_id}-p001",
                 phase_index: 1,
                 phase_name: "implement",
                 status: "pending",
                 reason: "not-valid"
               }
             })
  end

  defp started_run_state(run_id) do
    {:ok, event} =
      Run.handle_command(Run.initial_state(), %{
        type: "run.start",
        payload: %{
          run_id: run_id,
          task_id: "task-#{run_id}",
          project_id: "project-test-run_id",
          workflow_snapshot: %{}
        }
      })

    Run.apply_event(Run.initial_state(), %{event_type: event.event_type, payload: event.payload})
  end
end
