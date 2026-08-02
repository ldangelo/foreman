defmodule ForemanServer.AggregateTest do
  use ExUnit.Case

  alias ForemanServer.{Aggregate, AggregateRouter, CommandRouter, EventStore}

  alias ForemanServer.Aggregates.{
    BoardItemStateMachine,
    InboxThread,
    Integration,
    Phase,
    PlanningFlow,
    Project,
    Recovery,
    Run,
    Scheduler,
    Task,
    VcsOperation,
    Worker
  }

  alias ForemanServer.Aggregates.BoardItemStateMachine.State, as: BoardItemState
  alias ForemanServer.Aggregates.Phase.State, as: PhaseState
  alias ForemanServer.Aggregates.PlanningFlow.State, as: PlanningFlowState
  alias ForemanServer.Aggregates.Project.State, as: ProjectState

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "foreman-aggregate-test-#{System.unique_integer([:positive])}")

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

  test "project aggregate rejects duplicate registrations and validates updates" do
    assert {:ok, %{event: %{event_type: "ProjectRegistered"}}} =
             CommandRouter.handle(%{
               command_id: "project-register-1",
               command_type: "project.register",
               payload: %{project_id: "proj-agg", path: "/tmp/proj-agg"}
             })

    assert {:error, {:already_exists, :project, "proj-agg"}} =
             CommandRouter.handle(%{
               command_id: "project-register-duplicate",
               command_type: "project.register",
               payload: %{project_id: "proj-agg", path: "/tmp/proj-agg"}
             })

    assert {:error, {:invalid_project_status, "unknown"}} =
             AggregateRouter.route("project.update", %{project_id: "proj-agg", status: "unknown"})
  end

  test "project aggregate state struct gating" do
    assert Project.initial_state() ==
             %ProjectState{
               exists?: false,
               status: nil,
               config: %{},
               registered_at: nil,
               updated_at: nil
             }

    assert {:error, :project_not_registered} =
             AggregateRouter.route("project.run.start", %{project_id: "proj-run-gate"})

    assert {:ok, %{event: %{event_type: "ProjectRegistered"}}} =
             CommandRouter.handle(%{
               command_id: "project-register-run-gate",
               command_type: "project.register",
               payload: %{project_id: "proj-run-gate", path: "/tmp/proj-run-gate"}
             })

    assert :unhandled =
             AggregateRouter.route("project.run.start", %{project_id: "proj-run-gate"})

    assert {:ok, %{event: %{event_type: "ProjectArchived"}}} =
             CommandRouter.handle(%{
               command_id: "project-archive-run-gate",
               command_type: "project.archive",
               payload: %{project_id: "proj-run-gate"}
             })

    assert {:error, :project_archived} =
             AggregateRouter.route("project.run.start", %{project_id: "proj-run-gate"})
  end

  test "project aggregate replays ProjectUpdated status and name into State" do
    project_id = "proj-update-replay"

    assert {:ok, _} =
             CommandRouter.handle(%{
               command_id: "project-register-replay",
               command_type: "project.register",
               payload: %{project_id: project_id, path: "/tmp/#{project_id}"}
             })

    assert {:ok, _} =
             CommandRouter.handle(%{
               command_id: "project-update-archive-replay",
               command_type: "project.update",
               payload: %{
                 project_id: project_id,
                 status: "archived",
                 name: "renamed-proj",
                 config: %{branch: "main"}
               }
             })

    assert {:error, :project_archived} =
             AggregateRouter.route("project.run.start", %{project_id: project_id})

    state_after_update = fold_events_for(project_id)

    assert state_after_update.status == "archived"
    assert state_after_update.config[:name] == "renamed-proj"
    assert state_after_update.config[:branch] == "main"
  end

  test "project aggregate gates project.run.start when state.status is the :archived atom" do
    project_id = "proj-atom-gate"

    assert {:ok, _} =
             CommandRouter.handle(%{
               command_id: "project-register-atom",
               command_type: "project.register",
               payload: %{project_id: project_id, path: "/tmp/#{project_id}"}
             })

    atom_state = %ProjectState{
      Project.initial_state()
      | exists?: true,
        status: :archived,
        config: %{}
    }

    assert {:error, :project_archived} =
             Project.handle_command(atom_state, %{
               type: "project.run.start",
               payload: %{project_id: project_id}
             })
  end

  test "planning_flow aggregate replays events into typed State" do
    flow_id = "plan-typed-state-replay"
    traceability_key = "#{flow_id}:create-prd"

    assert PlanningFlow.initial_state() ==
             %PlanningFlowState{
               exists?: false,
               prd_id: nil,
               trd_id: nil,
               phases: [],
               started_at: nil,
               completed_at: nil,
               commands: [],
               traces: %{}
             }

    assert {:ok, started_spec} =
             PlanningFlow.handle_command(PlanningFlow.initial_state(), %{
               type: "plan.prd",
               payload: %{
                 flow_id: flow_id,
                 prd_id: "prd-1",
                 trd_id: "trd-1",
                 phases: [%{id: "create-prd", name: "Create PRD"}],
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, started_event} = EventStore.append(started_spec)
    started_state = PlanningFlow.apply_event(PlanningFlow.initial_state(), started_event)

    assert {:ok, phase_started_spec} =
             PlanningFlow.handle_command(started_state, %{
               type: "plan.phase.start",
               payload: %{
                 flow_id: flow_id,
                 phase_id: "create-prd",
                 status: "in_progress",
                 started_at: "2026-08-01T00:01:00Z"
               }
             })

    assert {:ok, phase_started_event} = EventStore.append(phase_started_spec)
    phase_started_state = PlanningFlow.apply_event(started_state, phase_started_event)

    assert {:ok, trace_spec} =
             PlanningFlow.handle_command(phase_started_state, %{
               type: "planning.trace.link",
               payload: %{
                 flow_id: flow_id,
                 phase_id: "create-prd",
                 traceability_key: traceability_key,
                 artifact_path: "docs/PRD.md",
                 worker_event_id: "worker-event-1"
               }
             })

    assert {:ok, trace_event} = EventStore.append(trace_spec)
    traced_state = PlanningFlow.apply_event(phase_started_state, trace_event)

    assert {:ok, phase_completed_spec} =
             PlanningFlow.handle_command(traced_state, %{
               type: "plan.phase.complete",
               payload: %{
                 flow_id: flow_id,
                 phase_id: "create-prd",
                 status: "completed",
                 completed_at: "2026-08-01T00:02:00Z"
               }
             })

    assert {:ok, phase_completed_event} = EventStore.append(phase_completed_spec)
    phase_completed_state = PlanningFlow.apply_event(traced_state, phase_completed_event)

    assert {:ok, completed_spec} =
             PlanningFlow.handle_command(phase_completed_state, %{
               type: "plan.flow.complete",
               payload: %{
                 flow_id: flow_id,
                 completed_at: "2026-08-01T00:03:00Z"
               }
             })

    assert {:ok, completed_event} = EventStore.append(completed_spec)
    expected_state = PlanningFlow.apply_event(phase_completed_state, completed_event)
    replayed_state = fold_events_for("planning:#{flow_id}")

    assert replayed_state == expected_state
    assert match?(%PlanningFlowState{}, replayed_state)
    assert replayed_state.exists?
    assert replayed_state.completed?
    assert replayed_state.prd_id == "prd-1"
    assert replayed_state.trd_id == "trd-1"
    assert replayed_state.started_at == "2026-08-01T00:00:00Z"
    assert replayed_state.completed_at == "2026-08-01T00:03:00Z"
    assert replayed_state.phases == [%{id: "create-prd", name: "Create PRD"}]
    assert Enum.map(replayed_state.commands, & &1.phase_id) == ["create-prd", "create-prd"]
    assert Enum.map(replayed_state.commands, & &1.status) == ["in_progress", "completed"]
    assert replayed_state.traces[traceability_key].phase_id == "create-prd"
  end

  test "planning_flow handle_command/2 returns missing-key errors for plan.prd without prd_id" do
    assert {:error, {:missing_or_invalid, :prd_id}} =
             PlanningFlow.handle_command(PlanningFlow.initial_state(), %{
               type: "plan.prd",
               payload: %{flow_id: "plan-missing-prd"}
             })
  end

  test "planning_flow handle_command/2 returns missing-key errors for plan.trd without trd_id" do
    assert {:error, {:missing_or_invalid, :trd_id}} =
             PlanningFlow.handle_command(PlanningFlow.initial_state(), %{
               type: "plan.trd",
               payload: %{flow_id: "plan-missing-trd"}
             })
  end

  test "planning_flow handle_command/2 returns missing-key errors for plan.phase.start without phase_id" do
    active_state = %PlanningFlowState{PlanningFlow.initial_state() | exists?: true}

    assert {:error, {:missing_or_invalid, :phase_id}} =
             PlanningFlow.handle_command(active_state, %{
               type: "plan.phase.start",
               payload: %{flow_id: "plan-phase-start"}
             })
  end

  test "planning_flow handle_command/2 returns missing-key errors for plan.flow.complete without flow_id" do
    active_state = %PlanningFlowState{PlanningFlow.initial_state() | exists?: true}

    assert {:error, {:missing_or_invalid, :flow_id}} =
             PlanningFlow.handle_command(active_state, %{
               type: "plan.flow.complete",
               payload: %{}
             })
  end

  test "phase aggregate replays events into typed State" do
    run_id = "run-phase-typed-state"
    phase_id = "developer"
    stream = "phase:#{run_id}:#{phase_id}"
    initial_state = Phase.initial_state()

    assert initial_state ==
             %PhaseState{
               exists?: false,
               status: nil,
               attempt: 0,
               terminal?: nil,
               run_id: nil,
               phase_id: nil,
               started_at: nil,
               completed_at: nil,
               failed_at: nil,
               timed_out_at: nil,
               retried_at: nil,
               skipped_at: nil
             }

    assert {:ok, start_spec} =
             Phase.handle_command(initial_state, %{
               type: "phase.start",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 started_at: "2026-08-01T00:00:00Z",
                 task_id: "task-phase-typed-state"
               }
             })

    assert start_spec.payload.task_id == "task-phase-typed-state"
    assert {:ok, start_event} = EventStore.append(start_spec)
    started_state = Phase.apply_event(initial_state, start_event)

    assert {:ok, fail_spec} =
             Phase.handle_command(started_state, %{
               type: "phase.fail",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 failed_at: "2026-08-01T00:01:00Z",
                 reason: "needs retry"
               }
             })

    assert fail_spec.payload.reason == "needs retry"
    assert {:ok, fail_event} = EventStore.append(fail_spec)
    failed_state = Phase.apply_event(started_state, fail_event)

    assert {:ok, retry_spec} =
             Phase.handle_command(failed_state, %{
               type: "phase.retry",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 retried_at: "2026-08-01T00:02:00Z",
                 retry_reason: "manual"
               }
             })

    assert retry_spec.payload.retry_reason == "manual"
    assert {:ok, retry_event} = EventStore.append(retry_spec)
    retried_state = Phase.apply_event(failed_state, retry_event)

    assert {:ok, complete_spec} =
             Phase.handle_command(retried_state, %{
               type: "phase.complete",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 completed_at: "2026-08-01T00:03:00Z",
                 artifact_path: "artifacts/#{phase_id}.json"
               }
             })

    assert complete_spec.payload.artifact_path == "artifacts/#{phase_id}.json"
    assert {:ok, complete_event} = EventStore.append(complete_spec)
    expected_state = Phase.apply_event(retried_state, complete_event)
    replayed_state = fold_events_for(stream)

    assert replayed_state == expected_state
    assert match?(%PhaseState{}, replayed_state)
    assert replayed_state.exists?
    assert replayed_state.status == "completed"
    assert replayed_state.attempt == 1
    assert replayed_state.terminal?
    assert replayed_state.run_id == run_id
    assert replayed_state.phase_id == phase_id
    assert replayed_state.started_at == "2026-08-01T00:00:00Z"
    assert replayed_state.failed_at == "2026-08-01T00:01:00Z"
    assert replayed_state.retried_at == "2026-08-01T00:02:00Z"
    assert replayed_state.completed_at == "2026-08-01T00:03:00Z"
    assert replayed_state.timed_out_at == nil
    assert replayed_state.skipped_at == nil
  end

  test "phase aggregate gate preserves string status vocabulary" do
    status_by_event =
      [
        {"PhaseStarted", "in_progress"},
        {"PhaseCompleted", "completed"},
        {"PhaseFailed", "failed"},
        {"PhaseTimedOut", "timed_out"},
        {"PhaseRetried", "retrying"},
        {"PhaseSkipped", "skipped"}
      ]
      |> Enum.map(fn {event_type, expected_status} ->
        state =
          Aggregate.fold(Phase, [
            %{
              type: "PhaseStarted",
              payload: %{run_id: "run-phase-status", phase_id: "developer"}
            },
            %{type: event_type, payload: %{run_id: "run-phase-status", phase_id: "developer"}}
          ])

        {event_type, state.status, expected_status}
      end)

    assert Enum.map(status_by_event, fn {_event_type, status, _expected_status} -> status end) ==
             [
               "in_progress",
               "completed",
               "failed",
               "timed_out",
               "retrying",
               "skipped"
             ]

    assert Enum.all?(status_by_event, fn {_event_type, status, expected_status} ->
             is_binary(status) and status == expected_status
           end)
  end

  test "phase handle_command/2 rejects commands missing run_id or phase_id" do
    commands = [
      "phase.start",
      "phase.complete",
      "phase.fail",
      "phase.timeout",
      "phase.retry",
      "phase.skip"
    ]

    Enum.each(commands, fn type ->
      assert {:error, {:missing_or_invalid, :run_id}} =
               Phase.handle_command(Phase.initial_state(), %{
                 type: type,
                 payload: %{phase_id: "developer"}
               })

      assert {:error, {:missing_or_invalid, :phase_id}} =
               Phase.handle_command(Phase.initial_state(), %{
                 type: type,
                 payload: %{run_id: "run-phase-missing"}
               })
    end)
  end

  defp fold_events_for("planning:" <> _ = stream) do
    EventStore.all()
    |> Enum.filter(fn event -> event.stream_id == stream end)
    |> Enum.sort_by(& &1.stream_version)
    |> Enum.reduce(PlanningFlow.initial_state(), fn event, state ->
      PlanningFlow.apply_event(state, event)
    end)
  end

  defp fold_events_for("phase:" <> _ = stream) do
    EventStore.all()
    |> Enum.filter(fn event -> event.stream_id == stream end)
    |> Enum.sort_by(& &1.stream_version)
    |> Enum.reduce(Phase.initial_state(), fn event, state ->
      Phase.apply_event(state, event)
    end)
  end

  defp fold_events_for(project_id) do
    stream = "project:#{project_id}"

    EventStore.all()
    |> Enum.filter(fn event -> event.stream_id == stream end)
    |> Enum.sort_by(& &1.stream_version)
    |> Enum.reduce(Project.initial_state(), fn event, state ->
      Project.apply_event(state, event)
    end)
  end

  test "task aggregate validates lifecycle and preserves existing event names" do
    assert {:ok, %{event: %{event_type: "TaskCreated"}}} =
             CommandRouter.handle(%{
               command_id: "task-create-1",
               command_type: "task.create",
               payload: %{task_id: "task-agg", title: "Aggregate task", project_id: "test"}
             })

    assert {:ok, %{event: %{event_type: "TaskUpdated"}, projection: projection}} =
             CommandRouter.handle(%{
               command_id: "task-approve-1",
               command_type: "task.approve",
               payload: %{task_id: "task-agg"}
             })

    assert projection.tasks["task-agg"].status == "ready"

    assert {:ok, %{event: %{event_type: "TaskUpdated"}}} =
             CommandRouter.handle(%{
               command_id: "task-close-1",
               command_type: "task.close",
               payload: %{task_id: "task-agg"}
             })

    closed_state =
      Aggregate.fold(Task, [
        %{event_type: "TaskCreated", payload: %{task_id: "closed-task", status: "open"}},
        %{event_type: "TaskUpdated", payload: %{task_id: "closed-task", status: "closed"}}
      ])

    assert {:ok,
            %{
              event_type: "TaskUpdated",
              payload: %{task_id: "closed-task", status: "ready"}
            }} =
             Task.handle_command(closed_state, %{
               type: "task.approve",
               payload: %{task_id: "closed-task"}
             })

    merged_state =
      Aggregate.fold(Task, [
        %{event_type: "TaskCreated", payload: %{task_id: "merged-task", status: "open"}},
        %{event_type: "TaskUpdated", payload: %{task_id: "merged-task", status: "merged"}}
      ])

    assert {:error, {:invalid_task_transition, "merged", "ready"}} =
             Task.handle_command(merged_state, %{
               type: "task.approve",
               payload: %{task_id: "merged-task"}
             })

    assert {:error, :self_dependency} =
             AggregateRouter.route("task.add_dependency", %{
               task_id: "task-agg",
               depends_on: "task-agg"
             })
  end

  test "aggregate decisions carry expected stream version for optimistic concurrency" do
    assert {:ok, spec} =
             AggregateRouter.route("task.create", %{task_id: "task-versioned", project_id: "test"})

    assert spec.expected_stream_version == 0

    assert {:ok, event} = EventStore.append(spec)
    assert event.stream_version == 1

    stale_spec = %{spec | payload: Map.put(spec.payload, :title, "stale")}
    assert {:error, {:conflict, [expected: 0, actual: 1]}} = EventStore.append(stale_spec)
  end

  test "run and phase aggregates reject invalid transitions" do
    assert {:ok, %{event: %{event_type: "RunStarted"}}} =
             CommandRouter.handle(%{
               command_id: "run-start-1",
               command_type: "run.start",
               payload: %{run_id: "run-agg", task_id: "task-agg", project_id: "project-agg"}
             })

    assert {:ok, %{event: %{event_type: "RunDeleted"}}} =
             CommandRouter.handle(%{
               command_id: "run-delete-1",
               command_type: "run.delete",
               payload: %{run_id: "run-agg"}
             })

    assert {:error, {:run_terminal, "deleted"}} =
             CommandRouter.handle(%{
               command_id: "run-update-terminal",
               command_type: "run.update",
               payload: %{run_id: "run-agg", status: "in_progress"}
             })

    assert {:error, :phase_not_started} =
             AggregateRouter.route("phase.complete", %{run_id: "run-agg", phase_id: "dev"})

    assert {:ok, start_spec} =
             AggregateRouter.route("phase.start", %{run_id: "run-agg", phase_id: "dev"})

    assert {:ok, _} = EventStore.append(start_spec)

    assert {:ok, complete_spec} =
             AggregateRouter.route("phase.complete", %{run_id: "run-agg", phase_id: "dev"})

    assert complete_spec.event_type == "PhaseCompleted"
  end

  test "run aggregate allows delete on terminal runs but rejects already-deleted" do
    # Start a run
    assert {:ok, %{event: %{event_type: "RunStarted"}}} =
             CommandRouter.handle(%{
               command_id: "run-terminal-delete-1",
               command_type: "run.start",
               payload: %{
                 run_id: "run-terminal-delete",
                 task_id: "task-terminal",
                 project_id: "project-terminal"
               }
             })

    # Fail the run
    assert {:ok, %{event: %{event_type: "RunFailed"}}} =
             CommandRouter.handle(%{
               command_id: "run-terminal-delete-2",
               command_type: "run.fail",
               payload: %{run_id: "run-terminal-delete", project_id: "project-terminal"}
             })

    # Delete of failed run should succeed (cleanup/tombstoning)
    assert {:ok, %{event: %{event_type: "RunDeleted"}}} =
             CommandRouter.handle(%{
               command_id: "run-terminal-delete-3",
               command_type: "run.delete",
               payload: %{run_id: "run-terminal-delete"}
             })

    # Second delete should fail (already deleted)
    assert {:error, {:run_terminal, "deleted"}} =
             CommandRouter.handle(%{
               command_id: "run-terminal-delete-4",
               command_type: "run.delete",
               payload: %{run_id: "run-terminal-delete"}
             })

    # Update on deleted run should still fail
    assert {:error, {:run_terminal, "deleted"}} =
             CommandRouter.handle(%{
               command_id: "run-terminal-delete-5",
               command_type: "run.update",
               payload: %{run_id: "run-terminal-delete"}
             })
  end

  test "run PR lifecycle commands validate payloads and emit PR events" do
    cases = [
      {
        "run.pr.update",
        "PrUpdated",
        "run-pr-update",
        pr_payload(%{head_sha: "sha-update", base_branch: "main", phase: "developer"}),
        [:run_id, :project_id, :task_id, :pr_url, :branch_name, :head_sha, :base_branch, :phase]
      },
      {
        "run.pr.ready",
        "PrReady",
        "run-pr-ready",
        pr_payload(%{head_sha: "sha-ready", base_branch: "main"}),
        [:run_id, :project_id, :task_id, :pr_url, :branch_name, :head_sha, :base_branch]
      },
      {
        "run.pr.retarget",
        "PrRetargeted",
        "run-pr-retarget",
        pr_payload(%{
          head_sha: "sha-retarget",
          old_base_branch: "foreman/parent",
          new_base_branch: "main"
        }),
        [
          :run_id,
          :project_id,
          :task_id,
          :pr_url,
          :branch_name,
          :old_base_branch,
          :new_base_branch,
          :head_sha
        ]
      },
      {
        "run.pr.reset",
        "PrReset",
        "run-pr-reset",
        pr_payload(%{action: "closed", reason: "reset superseded the PR"}),
        [:run_id, :project_id, :task_id, :pr_url, :branch_name, :action, :reason]
      },
      {
        "run.pr.merge",
        "PrMerged",
        "run-pr-merge",
        pr_payload(%{
          merged_at: "2026-07-09T12:34:56Z",
          merge_commit_sha: "merge-sha"
        }),
        [:run_id, :project_id, :task_id, :pr_url, :branch_name]
      }
    ]

    Enum.each(cases, fn {command_type, event_type, run_id, payload, required_fields} ->
      started_run!(run_id)

      assert {:ok, %{event_type: ^event_type, stream_id: stream_id, payload: event_payload}} =
               AggregateRouter.route(command_type, Map.put(payload, :run_id, run_id))

      assert stream_id == "run:#{run_id}"
      assert event_payload.run_id == run_id
      assert event_payload.project_id == "project-1"
      assert event_payload.task_id == "task-1"
      assert event_payload.pr_url == "https://github.com/acme/foreman/pull/42"
      assert event_payload.branch_name == "foreman/task-1"
      assert Map.take(event_payload, Map.keys(payload)) == payload

      Enum.each(required_fields, fn missing_field ->
        assert {:error, {:missing_or_invalid, ^missing_field}} =
                 AggregateRouter.route(
                   command_type,
                   payload
                   |> Map.put(:run_id, run_id)
                   |> Map.delete(missing_field)
                 )
      end)
    end)

    started_run!("run-pr-merge-without-optional-metadata")

    assert {:ok, %{event_type: "PrMerged", payload: merge_payload}} =
             AggregateRouter.route(
               "run.pr.merge",
               pr_payload(%{}) |> Map.put(:run_id, "run-pr-merge-without-optional-metadata")
             )

    assert merge_payload.run_id == "run-pr-merge-without-optional-metadata"
    assert merge_payload.project_id == "project-1"

    started_run!("run-pr-reset-invalid-action")

    assert {:error, {:invalid_pr_reset_action, "kept"}} =
             AggregateRouter.route(
               "run.pr.reset",
               pr_payload(%{action: "kept", reason: "reset tried to preserve the PR"})
               |> Map.put(:run_id, "run-pr-reset-invalid-action")
             )
  end

  test "inbox aggregate validates duplicate messages and delivery targets" do
    assert {:ok, spec} =
             AggregateRouter.route("inbox.send", %{
               run_id: "run-inbox-agg",
               message_id: "msg-1",
               body: "hello"
             })

    assert {:ok, _} = EventStore.append(spec)

    assert {:error, {:already_exists, :message, "msg-1"}} =
             AggregateRouter.route("inbox.send", %{
               run_id: "run-inbox-agg",
               message_id: "msg-1",
               body: "hello again"
             })

    assert {:ok, delivery_spec} =
             AggregateRouter.route("inbox.delivery.update", %{
               run_id: "run-inbox-agg",
               message_id: "msg-1",
               delivery_status: "delivered"
             })

    assert delivery_spec.event_type == "InboxDeliveryUpdated"
  end

  test "worker aggregate folds imported worker events and validates sequence" do
    events = [
      %{event_type: "WorkerStarted", payload: %{run_id: "run", worker_id: "w", sequence: 0}},
      %{event_type: "WorkerHeartbeat", payload: %{run_id: "run", worker_id: "w", sequence: 1}},
      %{event_type: "AssistantMessage", payload: %{run_id: "run", worker_id: "w", sequence: 2}}
    ]

    state = Aggregate.fold(Worker, events)
    assert state.last_sequence == 2
    assert Worker.next_sequence(state) == 3
    assert state.assistant_messages == 1
  end

  test "scheduler, vcs, recovery, and integration aggregates tolerate historical replay" do
    scheduler =
      Aggregate.fold(Scheduler, [
        %{event_type: "SchedulerTaskClaimed", payload: %{task_id: "task-1", run_id: "run-1"}},
        %{event_type: "SchedulerTaskSkipped", payload: %{task_id: "task-2", reason: "capacity"}}
      ])

    assert scheduler.claims["task-1"].run_id == "run-1"
    assert scheduler.skips["task-2"].reason == "capacity"

    vcs =
      Aggregate.fold(VcsOperation, [
        %{event_type: "WorktreeCreated", payload: %{run_id: "run-1", worktree_path: "/tmp/wt"}},
        %{event_type: "PrMerged", payload: %{operation_id: "op-1"}}
      ])

    assert vcs.status == "merged"

    recovery =
      Aggregate.fold(Recovery, [
        %{event_type: "ExternalWorkerObserved", payload: %{run_id: "run-1"}},
        %{event_type: "WorkerRestarted", payload: %{run_id: "run-1"}}
      ])

    assert recovery.status == "recovering"
    assert length(recovery.observations) == 1

    integration =
      Aggregate.fold(Integration, [
        %{event_type: "IntegrationCommandIngested", payload: %{dedupe_key: "github:event-1"}}
      ])

    assert integration.seen?
    assert integration.dedupe_key == "github:event-1"
  end

  test "project, task, run, phase, and inbox folds tolerate imported map events" do
    assert Aggregate.fold(Project, [
             %{type: "ProjectRegistered", payload: %{project_id: "p", path: "/tmp/p"}}
           ]).exists?

    assert Aggregate.fold(Task, [%{type: "TaskCreated", payload: %{task_id: "t", status: "open"}}]).exists?

    assert Aggregate.fold(Run, [%{type: "RunStarted", payload: %{run_id: "r"}}]).exists?

    assert Aggregate.fold(Phase, [
             %{type: "PhaseStarted", payload: %{run_id: "r", phase_id: "dev"}}
           ]).status == "in_progress"

    assert Aggregate.fold(InboxThread, [
             %{type: "InboxMessageAppended", payload: %{run_id: "r", message_id: "m"}}
           ]).messages["m"].message_id == "m"
  end

  test "board_item_state_machine aggregate replays events into typed State" do
    item_id = "board-item-aggregate-replay"
    stream_id = "board_item:#{item_id}"

    assert {:ok, start_spec} =
             BoardItemStateMachine.handle_command(BoardItemStateMachine.initial_state(), %{
               type: "board_item.start",
               payload: %{item_id: item_id, updated_at: "2026-08-01T00:00:00Z"}
             })

    assert start_spec.payload.from == "backlog"
    assert start_spec.payload.to == "backlog"
    assert {:ok, _start_event} = EventStore.append(start_spec)

    assert {:ok, transition_spec} =
             Aggregate.decide(BoardItemStateMachine, stream_id, "board_item.transition", %{
               item_id: item_id,
               to: "in_progress",
               updated_at: "2026-08-01T00:01:00Z"
             })

    assert {:ok, _transition_event} = EventStore.append(transition_spec)
    {state, version} = Aggregate.load(BoardItemStateMachine, stream_id)

    assert state ==
             %BoardItemState{
               exists?: true,
               status: "in_progress",
               item_id: item_id,
               previous_status: "backlog",
               updated_at: "2026-08-01T00:01:00Z"
             }

    assert version == 2
  end

  test "board_item_state_machine aggregate rejects invalid transitions" do
    backlog_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid", from: "backlog", to: "backlog"}
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(backlog_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-invalid", to: "done"}
             })

    in_progress_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid-2", from: "backlog", to: "backlog"}
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid-2", from: "backlog", to: "in_progress"}
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(in_progress_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-invalid-2", to: "backlog"}
             })
  end

  test "board_item_state_machine terminal 'done' rejects any further command" do
    done_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-done", from: "backlog", to: "backlog"}
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-done", from: "backlog", to: "in_progress"}
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-done", from: "in_progress", to: "in_review"}
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-done", from: "in_review", to: "done"}
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(done_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-done", to: "blocked"}
             })
  end

  defp started_run!(run_id) do
    assert {:ok, spec} =
             AggregateRouter.route("run.start", %{
               run_id: run_id,
               task_id: "task-#{run_id}",
               project_id: "project-#{run_id}"
             })

    assert {:ok, _event} = EventStore.append(spec)
  end

  defp pr_payload(extra) do
    Map.merge(
      %{
        project_id: "project-1",
        task_id: "task-1",
        pr_url: "https://github.com/acme/foreman/pull/42",
        branch_name: "foreman/task-1"
      },
      extra
    )
  end
end
