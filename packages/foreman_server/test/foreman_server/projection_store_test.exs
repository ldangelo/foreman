defmodule ForemanServer.ProjectionStoreTest do
  use ExUnit.Case, async: false

  alias EventStore.EventData
  alias ForemanServer.EventStore, as: Store
  alias ForemanServer.ProjectionStore

  alias ForemanServer.TestSupport.ProjectionStoreReset

  setup do
    # Use the canonical reset helper so a partial-shape state left by a
    # prior failing test (e.g. missing `:project_active_runs`) cannot
    # crash this setup with a badkey.
    ProjectionStoreReset.reset!()

    on_exit(fn ->
      ProjectionStoreReset.reset!()
      :ok
    end)

    :ok
  end

  test "subscribe with replay_existing replays already-committed events" do
    project_id = "project-subscribe-#{System.unique_integer([:positive])}"
    stream_id = "project:#{project_id}"

    event = %EventData{
      event_type: "ProjectRegistered",
      data: %{project_id: project_id, path: "/tmp/#{project_id}"},
      metadata: %{}
    }

    assert :ok = Store.append_to_stream(stream_id, 0, [event])

    assert :ok = ProjectionStore.subscribe(replay_existing: true)
    assert_replayed_project_registered(project_id)
  end

  test "subscribe rejects unknown options, non-boolean replay_existing, and duplicate keys" do
    assert_raise ArgumentError, fn -> ProjectionStore.subscribe(bogus: true) end
    assert_raise ArgumentError, fn -> ProjectionStore.subscribe(replay_existing: "yes") end

    assert_raise ArgumentError, fn ->
      ProjectionStore.subscribe(replay_existing: true, replay_existing: false)
    end

    assert :ok = ProjectionStore.subscribe()
    assert :ok = ProjectionStore.subscribe(replay_existing: false)
  end

  # The work-request surface was deleted, but an event store written before
  # that may still hold these events. Projecting one must skip it, not crash
  # `ProjectionStore` (which rebuilds from the whole log at boot).
  test "a legacy WorkSubmitted event is ignored and later events still project" do
    project_id = "project-after-legacy-#{System.unique_integer([:positive])}"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "WorkSubmitted",
                 payload: %{work_id: "work-legacy", run_id: "run-legacy", project_id: "p"}
               },
               %{
                 event_type: "ProjectRegistered",
                 payload: %{project_id: project_id, path: "/tmp/#{project_id}", name: "After"}
               }
             ])

    assert %{project_id: ^project_id} = ProjectionStore.project(project_id)
  end

  test "a resumed PhaseRetried keeps the phase in_progress and advances attempt; others do not" do
    suffix = System.unique_integer([:positive])
    run_id = "run-retry-#{suffix}"
    phase_id = "phase-retry-#{suffix}"

    started = %{
      event_type: "PhaseStarted",
      payload: %{
        phase_id: phase_id,
        run_id: run_id,
        index: 1,
        name: "dev",
        attempt: 1,
        artifact_template: "t"
      }
    }

    retried = fn reason, attempt ->
      %{
        event_type: "PhaseRetried",
        payload: %{
          phase_id: phase_id,
          run_id: run_id,
          index: 1,
          attempt: attempt,
          reason: reason
        }
      }
    end

    assert :ok = ProjectionStore.apply_events([started, retried.("failed", 2)])
    assert %{status: "in_progress", attempt: 1} = ProjectionStore.phase_projection(phase_id)

    assert :ok = ProjectionStore.apply_events([retried.("resumed", 2)])
    assert %{status: "in_progress", attempt: 2} = ProjectionStore.phase_projection(phase_id)

    # A retry recorded before the typed event existed is tolerated and changes nothing.
    assert :ok =
             ProjectionStore.apply_events([
               %{event_type: "PhaseRetried", payload: %{phase_id: phase_id, run_id: run_id}}
             ])

    assert %{status: "in_progress", attempt: 2} = ProjectionStore.phase_projection(phase_id)
  end

  test "RunRecoveryAttempted folds into run.recovery as the latest record; a stream without one has none" do
    run_id = "run-recovery-#{System.unique_integer([:positive])}"

    started = %{
      event_type: "RunStarted",
      payload: %{run_id: run_id, project_id: "p", task_id: "t", workflow_snapshot: %{}}
    }

    assert :ok = ProjectionStore.apply_events([started])
    refute Map.has_key?(ProjectionStore.run(run_id), :recovery)

    recorded = fn payload ->
      %{
        event_type: "RunRecoveryAttempted",
        payload: Map.merge(%{run_id: run_id, elapsed_since_boot_ms: 700}, payload)
      }
    end

    assert :ok = ProjectionStore.apply_events([recorded.(%{outcome: "resumed"})])

    assert ProjectionStore.run(run_id).recovery == %{
             outcome: "resumed",
             elapsed_since_boot_ms: 700
           }

    # A replayed event carries string keys and folds to the same shape; the latest wins.
    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "RunRecoveryAttempted",
                 payload: %{
                   "run_id" => run_id,
                   "outcome" => "effect_blocked",
                   "elapsed_since_boot_ms" => 900,
                   "effect_class" => "push",
                   "effect_key" => "k",
                   "effect_verdict" => "unknown"
                 }
               }
             ])

    assert ProjectionStore.run(run_id).recovery == %{
             outcome: "effect_blocked",
             elapsed_since_boot_ms: 900,
             effect_class: "push",
             effect_key: "k",
             effect_verdict: "unknown"
           }
  end

  describe "PhaseStarted input_artifacts" do
    @sha String.duplicate("e", 64)

    defp started_payload(run_id, key_form, entries) do
      base = %{
        run_id: run_id,
        phase_id: run_id <> "-p002",
        index: 2,
        name: "second",
        attempt: 1,
        artifact_template: %{},
        input_artifacts: entries
      }

      case key_form do
        :atom -> base
        :string -> base |> Jason.encode!() |> Jason.decode!()
      end
    end

    defp seed_run!(run_id) do
      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "RunStarted",
                   payload: %{
                     run_id: run_id,
                     project_id: "p",
                     task_id: "t",
                     workflow_snapshot: %{}
                   }
                 }
               ])
    end

    for {form, unknown_key} <- [atom: :bytes, string: "bytes"] do
      test "#{form}-keyed entries decode and fold to the same four atom-keyed fields" do
        run_id = "run-inputs-#{System.unique_integer([:positive])}"
        seed_run!(run_id)

        entry = %{
          index: 0,
          source_phase: run_id <> "-p001",
          path: "artifacts/one.md",
          sha256: @sha
        }

        # `bytes` is a key outside the four: the codec keeps it, the fold drops it.
        payload = started_payload(run_id, unquote(form), [Map.put(entry, :bytes, 12)])

        assert %ForemanServer.Events.PhaseStarted{input_artifacts: [decoded]} =
                 ForemanServer.EventCodec.decode!("PhaseStarted", payload)

        assert Map.has_key?(decoded, unquote(unknown_key))

        assert :ok =
                 ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: payload}])

        assert [%{input_artifacts: [folded]}] = ProjectionStore.phases_for_run(run_id)
        assert folded == entry
      end
    end

    test "an entry key outside the four never becomes an atom" do
      run_id = "run-inputs-#{System.unique_integer([:positive])}"
      seed_run!(run_id)
      unknown = "novel_key_#{System.unique_integer([:positive])}"

      payload =
        started_payload(run_id, :string, [
          %{"index" => 0, "source_phase" => "s", "path" => "p", "sha256" => @sha}
        ])

      payload = put_in(payload, ["input_artifacts", Access.at(0), unknown], "x")

      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
      assert :ok = ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: payload}])
      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end

      assert [%{input_artifacts: [%{index: 0, source_phase: "s", path: "p", sha256: @sha} = f]}] =
               ProjectionStore.phases_for_run(run_id)

      assert map_size(f) == 4
    end

    test "an empty list is kept, and a non-map entry is dropped" do
      run_id = "run-inputs-#{System.unique_integer([:positive])}"
      seed_run!(run_id)

      assert :ok =
               ProjectionStore.apply_events([
                 %{event_type: "PhaseStarted", payload: started_payload(run_id, :atom, [])}
               ])

      assert [%{input_artifacts: []}] = ProjectionStore.phases_for_run(run_id)

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "PhaseStarted",
                   payload: started_payload(run_id, :atom, ["junk", 7])
                 }
               ])

      assert [%{input_artifacts: []}] = ProjectionStore.phases_for_run(run_id)
    end

    test "a PhaseStarted recorded before the field existed decodes and folds with no inputs" do
      run_id = "run-inputs-#{System.unique_integer([:positive])}"
      seed_run!(run_id)

      old =
        started_payload(run_id, :atom, nil) |> Map.delete(:input_artifacts)

      assert %ForemanServer.Events.PhaseStarted{input_artifacts: nil} =
               ForemanServer.EventCodec.decode!("PhaseStarted", old)

      assert :ok = ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: old}])
      assert [entry] = ProjectionStore.phases_for_run(run_id)
      refute Map.has_key?(entry, :input_artifacts)
    end
  end

  describe "PhaseStarted execution_profile" do
    @profile %{
      backend: "host_workflow",
      filesystem: %{state: "unenforced", reason: "runs on the host"},
      network: %{state: "unenforced", reason: "no enforcement point"},
      credentials: %{state: "unenforced", reason: "see PRD-2026-aba4b79c"},
      cleanup: %{state: "enforced", reason: nil}
    }

    defp profile_payload(run_id, key_form, profile) do
      base = %{
        run_id: run_id,
        phase_id: run_id <> "-p001",
        index: 1,
        name: "first",
        attempt: 1,
        artifact_template: %{},
        execution_profile: profile
      }

      case key_form do
        :atom -> base
        :string -> base |> Jason.encode!() |> Jason.decode!()
      end
    end

    for {form, unknown_key} <- [atom: :bytes, string: "bytes"] do
      test "#{form}-keyed profile decodes, then folds to the same atom-keyed shape with unknown keys dropped" do
        run_id = "run-profile-#{System.unique_integer([:positive])}"
        seed_run!(run_id)

        profile =
          @profile
          |> Map.put(:bytes, 12)
          |> Map.update!(:filesystem, &Map.put(&1, :bytes, 3))

        payload = profile_payload(run_id, unquote(form), profile)

        assert %ForemanServer.Events.PhaseStarted{execution_profile: decoded} =
                 ForemanServer.EventCodec.decode!("PhaseStarted", payload)

        assert Map.has_key?(decoded, unquote(unknown_key))

        assert :ok =
                 ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: payload}])

        assert [%{execution_profile: folded}] = ProjectionStore.phases_for_run(run_id)
        assert folded == @profile
      end
    end

    test "a key outside the declared set never becomes an atom" do
      run_id = "run-profile-#{System.unique_integer([:positive])}"
      seed_run!(run_id)
      top = "novel_top_#{System.unique_integer([:positive])}"
      inner = "novel_inner_#{System.unique_integer([:positive])}"

      payload =
        run_id
        |> profile_payload(:string, @profile)
        |> put_in(["execution_profile", top], %{"state" => "enforced"})
        |> put_in(["execution_profile", "network", inner], "x")

      for key <- [top, inner] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
      end

      assert :ok = ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: payload}])

      for key <- [top, inner] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
      end

      assert [%{execution_profile: folded}] = ProjectionStore.phases_for_run(run_id)
      assert folded == @profile
    end

    test "the skill verdict TRD-022 adds is kept; a malformed property is dropped, not guessed" do
      run_id = "run-profile-#{System.unique_integer([:positive])}"
      seed_run!(run_id)

      profile =
        @profile
        |> Map.put(:skill, %{"state" => "unverifiable", "reason" => "claude has no skill dir"})
        |> Map.put(:network, "unenforced")
        |> Map.put(:cleanup, %{state: "maybe", reason: nil})

      assert :ok =
               ProjectionStore.apply_events([
                 %{event_type: "PhaseStarted", payload: profile_payload(run_id, :atom, profile)}
               ])

      assert [%{execution_profile: folded}] = ProjectionStore.phases_for_run(run_id)

      assert folded ==
               @profile
               |> Map.drop([:network, :cleanup])
               |> Map.put(:skill, %{state: "unverifiable", reason: "claude has no skill dir"})
    end

    for {state, kept?} <- [
          {"available", true},
          {"unverifiable", true},
          {"missing", false},
          {"enforced", false}
        ] do
      test "a skill entry in state #{state} is #{if kept?, do: "kept", else: "dropped"}" do
        run_id = "run-profile-#{System.unique_integer([:positive])}"
        seed_run!(run_id)
        profile = Map.put(@profile, :skill, %{state: unquote(state), reason: nil})

        assert :ok =
                 ProjectionStore.apply_events([
                   %{event_type: "PhaseStarted", payload: profile_payload(run_id, :atom, profile)}
                 ])

        assert [%{execution_profile: folded}] = ProjectionStore.phases_for_run(run_id)

        if unquote(kept?) do
          assert folded.skill == %{state: unquote(state), reason: nil}
        else
          refute Map.has_key?(folded, :skill)
        end
      end
    end

    test "a PhaseStarted with no profile (an old stream) leaves the entry without one" do
      run_id = "run-profile-#{System.unique_integer([:positive])}"
      seed_run!(run_id)
      payload = run_id |> profile_payload(:atom, nil) |> Map.delete(:execution_profile)

      assert %ForemanServer.Events.PhaseStarted{execution_profile: nil} =
               ForemanServer.EventCodec.decode!("PhaseStarted", payload)

      assert :ok = ProjectionStore.apply_events([%{event_type: "PhaseStarted", payload: payload}])
      assert [entry] = ProjectionStore.phases_for_run(run_id)
      refute Map.has_key?(entry, :execution_profile)
    end
  end

  test "projects are registered and updated from state.projects" do
    project_id = "project-1"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRegistered",
                 payload: %{project_id: project_id, path: "/tmp/project-1", name: "Project One"}
               }
             ])

    assert ProjectionStore.project(project_id) == %{
             project_id: project_id,
             path: "/tmp/project-1",
             status: "active",
             archived?: false,
             config: %{},
             task_provider: nil,
             health: %{ok: true},
             name: "Project One"
           }

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectUpdated",
                 payload: %{
                   project_id: project_id,
                   status: "degraded",
                   config: %{region: "iad"},
                   health: %{ok: false},
                   name: "Project Uno"
                 }
               }
             ])

    assert ProjectionStore.project(project_id) == %{
             project_id: project_id,
             path: "/tmp/project-1",
             status: "degraded",
             archived?: false,
             config: %{region: "iad"},
             task_provider: nil,
             health: %{ok: false},
             name: "Project Uno"
           }
  end

  test "legacy project events carrying default_branch still project, without inventing one" do
    project_id = "legacy-branch-#{System.unique_integer([:positive])}"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRegistered",
                 payload: %{
                   project_id: project_id,
                   path: "/tmp/legacy",
                   default_branch: "develop"
                 }
               },
               %{
                 event_type: "ProjectUpdated",
                 payload: %{project_id: project_id, default_branch: "trunk", name: "Legacy"}
               }
             ])

    project = ProjectionStore.project(project_id)
    assert project.name == "Legacy"
    refute Map.has_key?(project, :default_branch)

    bare = "bare-#{System.unique_integer([:positive])}"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRegistered",
                 payload: %{project_id: bare, path: "/tmp/bare"}
               }
             ])

    refute Map.has_key?(ProjectionStore.project(bare), :default_branch)
  end

  test "projects can be archived and reactivated" do
    project_id = "project-2"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRegistered",
                 payload: %{project_id: project_id, path: "/tmp/project-2"}
               },
               %{event_type: "ProjectArchived", payload: %{project_id: project_id}}
             ])

    assert ProjectionStore.project(project_id).status == "archived"
    assert ProjectionStore.project(project_id).archived? == true

    assert :ok =
             ProjectionStore.apply_events([
               %{event_type: "ProjectReactivated", payload: %{project_id: project_id}}
             ])

    assert ProjectionStore.project(project_id).status == "active"
    assert ProjectionStore.project(project_id).archived? == false
  end

  test "task_provider projects onto the read model for ProjectRegistered and ProjectUpdated" do
    project_id = "project-task-provider"

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRegistered",
                 payload: %{
                   project_id: project_id,
                   path: "/tmp/project",
                   task_provider: %{
                     provider: :beads,
                     config: %{"database_path" => "/tmp/project.db"}
                   }
                 }
               }
             ])

    assert %{task_provider: %{provider: :beads}} = ProjectionStore.project(project_id)

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectUpdated",
                 payload: %{
                   project_id: project_id,
                   task_provider: %{
                     provider: :custom,
                     config: %{"database_path" => "/tmp/project.db"}
                   }
                 }
               }
             ])

    assert %{task_provider: %{provider: :custom}} = ProjectionStore.project(project_id)

    # ProjectUpdated without task_provider preserves the existing field.
    assert :ok =
             ProjectionStore.apply_events([
               %{event_type: "ProjectUpdated", payload: %{project_id: project_id, status: "ok"}}
             ])

    assert %{task_provider: %{provider: :custom}} = ProjectionStore.project(project_id)
  end

  test "enumerates reserved runs by project and removes released reservations" do
    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRunReserved",
                 payload: %{project_id: "project-a", run_id: "run-2"}
               },
               %{
                 event_type: "ProjectRunReserved",
                 payload: %{project_id: "project-a", run_id: "run-1"}
               },
               %{
                 event_type: "ProjectRunReserved",
                 payload: %{project_id: "project-b", run_id: "run-9"}
               },
               %{
                 event_type: "ProjectRunReserved",
                 payload: %{project_id: "project-a", run_id: "run-1"}
               }
             ])

    assert ProjectionStore.list_projects_with_active_runs() == [
             {"project-a", ["run-1", "run-2"]},
             {"project-b", ["run-9"]}
           ]

    assert :ok =
             ProjectionStore.apply_events([
               %{
                 event_type: "ProjectRunReservationReleased",
                 payload: %{project_id: "project-a", run_id: "run-2"}
               },
               %{
                 event_type: "ProjectRunReservationReleased",
                 payload: %{project_id: "project-b", run_id: "run-9"}
               }
             ])

    assert ProjectionStore.list_projects_with_active_runs() == [{"project-a", ["run-1"]}]
  end

  test "lists no active runs when the projection store is empty" do
    assert ProjectionStore.list_projects_with_active_runs() == []
  end

  test "legacy run_projection/1 is removed" do
    refute function_exported?(ProjectionStore, :run_projection, 1)
  end

  describe "task queries for orphan-run recovery" do
    test "list_tasks/0 returns every projected task sorted by task_id" do
      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskCreated",
                   payload: %{
                     task_id: "task-z",
                     project_id: "p",
                     title: "z",
                     status: "open",
                     task_type: "ops"
                   }
                 },
                 %{
                   event_type: "TaskCreated",
                   payload: %{
                     task_id: "task-a",
                     project_id: "p",
                     title: "a",
                     status: "open",
                     task_type: "ops"
                   }
                 }
               ])

      assert [%{task_id: "task-a"}, %{task_id: "task-z"}] = ProjectionStore.list_tasks()
    end

    test "tasks_by_run_id/1 returns in-progress tasks bound to the given run, filtering already-acknowledged" do
      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskCreated",
                   payload: %{
                     task_id: "task-1",
                     project_id: "p",
                     title: "1",
                     status: "open",
                     task_type: "ops"
                   }
                 },
                 %{
                   event_type: "TaskCreated",
                   payload: %{
                     task_id: "task-2",
                     project_id: "p",
                     title: "2",
                     status: "open",
                     task_type: "ops"
                   }
                 }
               ])

      run_id = "run-orphan-1"

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskApproved",
                   payload: %{
                     task_id: "task-1",
                     run_id: run_id,
                     approval_id: "approval-1",
                     approved_by: "tester",
                     approved_at: "2026-08-10T00:00:00Z",
                     workflow_snapshot: nil
                   }
                 },
                 %{
                   event_type: "TaskApproved",
                   payload: %{
                     task_id: "task-2",
                     run_id: run_id,
                     approval_id: "approval-1",
                     approved_by: "tester",
                     approved_at: "2026-08-10T00:00:00Z",
                     workflow_snapshot: nil
                   }
                 },
                 %{
                   event_type: "TaskRunTerminated",
                   payload: %{
                     task_id: "task-1",
                     run_id: run_id,
                     acknowledged_at: "2026-08-10T00:00:00Z"
                   }
                 }
               ])

      assert [%{task_id: "task-2"}] = ProjectionStore.tasks_by_run_id(run_id)
    end

    test "tasks_by_run_id/1 returns empty list when no tasks are bound to the run" do
      assert [] = ProjectionStore.tasks_by_run_id("run-nothing")
    end
  end

  # A cancelled run's executor stops without settling its task, so the `TaskRunTerminated` that
  # acknowledges it carries `outcome: "cancelled"` and settles the task in the same event.
  describe "TaskRunTerminated outcome" do
    test "a cancelled outcome settles the task to failed; an acknowledgement without one leaves it in_progress" do
      n = System.unique_integer([:positive])
      project_id = "p-outcome-#{n}"
      {cancelled_task, cancelled_run} = {"task-cancelled-#{n}", "run-cancelled-#{n}"}
      {ended_task, ended_run} = {"task-ended-#{n}", "run-ended-#{n}"}

      assert :ok =
               ProjectionStore.apply_events(
                 in_progress_task_events(project_id, {cancelled_task, cancelled_run}) ++
                   in_progress_task_events(project_id, {ended_task, ended_run})
               )

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskRunTerminated",
                   payload: %{
                     task_id: cancelled_task,
                     run_id: cancelled_run,
                     reason: "superseded by another task",
                     outcome: "cancelled",
                     acknowledged_at: "2026-08-10T00:01:00Z"
                   }
                 },
                 %{
                   event_type: "TaskRunTerminated",
                   payload: %{
                     task_id: ended_task,
                     run_id: ended_run,
                     reason: "run_failed",
                     acknowledged_at: "2026-08-10T00:01:00Z"
                   }
                 }
               ])

      cancelled_row = ProjectionStore.task_projection(cancelled_task)
      assert cancelled_row.status == "failed"
      assert cancelled_row.failure_reason == "run_cancelled"
      assert cancelled_row.run_id == cancelled_run
      assert cancelled_row.acknowledged_run_id == cancelled_run
      assert cancelled_row.run_terminal_reason == "superseded by another task"

      ended_row = ProjectionStore.task_projection(ended_task)
      assert ended_row.status == "in_progress"
      assert Map.get(ended_row, :failure_reason) == nil
      assert ended_row.acknowledged_run_id == ended_run

      # Neither acknowledged task reads as a queued run, or as a deferred task to re-admit.
      assert ProjectionStore.pending_run(cancelled_run) == nil
      assert ProjectionStore.pending_run(ended_run) == nil
      assert ProjectionStore.deferred_task_ids(project_id) == []
    end

    test "TaskRetried reopens the settled task and clears the failure" do
      n = System.unique_integer([:positive])
      {task_id, run_id} = {"task-retried-#{n}", "run-retried-#{n}"}

      assert :ok =
               ProjectionStore.apply_events(
                 in_progress_task_events("p-retried-#{n}", {task_id, run_id}) ++
                   [
                     %{
                       event_type: "TaskRunTerminated",
                       payload: %{
                         task_id: task_id,
                         run_id: run_id,
                         reason: "run_cancelled",
                         outcome: "cancelled",
                         acknowledged_at: "2026-08-10T00:01:00Z"
                       }
                     },
                     %{
                       event_type: "TaskRetried",
                       payload: %{task_id: task_id, previous_run_id: run_id}
                     }
                   ]
               )

      assert %{status: "open", run_id: nil, acknowledged_run_id: nil, failure_reason: nil} =
               ProjectionStore.task_projection(task_id)
    end
  end

  # foreman-nfizr: `BeadsWatcher` scopes the approval it re-sends after `task.retry` by the
  # task's retry count, so the read model has to count every reset and nothing else.
  describe "task retry_count" do
    test "starts at 0 and counts each TaskRetried, clearing the run binding every time" do
      task_id = "task-retry-count-#{System.unique_integer([:positive])}"

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskCreated",
                   payload: %{
                     task_id: task_id,
                     project_id: "p",
                     title: "t",
                     status: "open",
                     task_type: "ops"
                   }
                 }
               ])

      assert %{retry_count: 0} = ProjectionStore.task_projection(task_id)

      for attempt <- 1..2 do
        run_id = "run-retry-count-#{task_id}-#{attempt}"

        assert :ok =
                 ProjectionStore.apply_events([
                   %{
                     event_type: "TaskApproved",
                     payload: %{
                       task_id: task_id,
                       run_id: run_id,
                       approval_id: "approval-#{attempt}",
                       approved_by: "tester",
                       approved_at: "2026-08-10T00:00:00Z",
                       workflow_snapshot: nil
                     }
                   }
                 ])

        # Approving does not count: only a reset does.
        assert %{retry_count: count} = ProjectionStore.task_projection(task_id)
        assert count == attempt - 1

        assert :ok =
                 ProjectionStore.apply_events([
                   %{
                     event_type: "TaskRetried",
                     payload: %{task_id: task_id, previous_run_id: run_id}
                   }
                 ])

        assert %{retry_count: ^attempt, status: "open", run_id: nil, approval_id: nil} =
                 ProjectionStore.task_projection(task_id)
      end
    end
  end

  describe "run_logs/1" do
    test "returns not_found for unknown run and empty success for known run without output" do
      assert {:error, :run_not_found} = ProjectionStore.run_logs("missing-run")

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "RunStarted",
                   payload: %{run_id: "run-empty", project_id: "project-1"}
                 }
               ])

      assert {:ok,
              %{
                run_id: "run-empty",
                entries: [],
                count: 0,
                limit: 500,
                truncated: false,
                omitted_entries: 0,
                omitted_bytes: 0
              }} = ProjectionStore.run_logs("run-empty")
    end

    test "projects WorkerStdout and WorkerStderr as ordered durable log entries" do
      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "RunStarted",
                   payload: %{run_id: "run-logs", project_id: "project-1"}
                 },
                 %{
                   event_type: "WorkerStdout",
                   payload: %{
                     run_id: "run-logs",
                     worker_id: "worker-b",
                     sequence: 2,
                     line: "out two",
                     timestamp: "2026-08-27T00:00:02Z"
                   }
                 },
                 %{
                   event_type: "WorkerStderr",
                   payload: %{
                     run_id: "run-logs",
                     worker_id: "worker-a",
                     sequence: 1,
                     line: "err one",
                     timestamp: "2026-08-27T00:00:01Z"
                   }
                 }
               ])

      assert {:ok, result} = ProjectionStore.run_logs("run-logs")
      assert result.count == 2
      assert result.truncated == false

      assert [first, second] = result.entries
      assert first.channel == "stderr"
      assert first.content == "err one"
      assert first.worker_id == "worker-a"
      assert first.stream_id == "worker:run-logs:worker-a"
      assert first.sequence == 1

      assert second.channel == "stdout"
      assert second.content == "out two"
      assert second.worker_id == "worker-b"
    end

    test "keeps the latest 500 log entries with truncation metadata" do
      events =
        [%{event_type: "RunStarted", payload: %{run_id: "run-tail", project_id: "project-1"}}] ++
          for n <- 1..505 do
            %{
              event_type: "WorkerStdout",
              payload: %{
                run_id: "run-tail",
                worker_id: "worker-1",
                sequence: n,
                line: "line-#{n}",
                timestamp: "2026-08-27T00:00:00Z"
              }
            }
          end

      assert :ok = ProjectionStore.apply_events(events)
      assert {:ok, result} = ProjectionStore.run_logs("run-tail")
      assert result.count == 500
      assert result.truncated == true
      assert result.omitted_entries == 5
      assert hd(result.entries).content == "line-6"
      assert List.last(result.entries).content == "line-505"
    end
  end

  describe "run_logs/2" do
    defp log_events(run_id, count, line \\ fn n -> "line-#{n}" end) do
      [%{event_type: "RunStarted", payload: %{run_id: run_id, project_id: "project-1"}}] ++
        for n <- 1..count do
          %{
            event_type: "WorkerStdout",
            payload: %{
              run_id: run_id,
              worker_id: "worker-1",
              sequence: n,
              line: line.(n),
              timestamp: "2026-08-27T00:00:00Z"
            }
          }
        end
    end

    test "returns more than the default tail when asked, and reports the read it made" do
      assert :ok = ProjectionStore.apply_events(log_events("run-long", 505))
      max = ProjectionStore.run_logs_max_limit()

      assert {:ok, %{count: 505, truncated: false, omitted_entries: 0, max_limit: ^max} = all} =
               ProjectionStore.run_logs("run-long", limit: max)

      assert all.limit == max
      assert hd(all.entries).content == "line-1"

      assert {:ok, %{count: 100, limit: 100, truncated: true, omitted_entries: 405} = part} =
               ProjectionStore.run_logs("run-long", limit: 100)

      assert hd(part.entries).content == "line-406"
      assert List.last(part.entries).content == "line-505"

      assert {:error, :run_not_found} = ProjectionStore.run_logs("missing-run", limit: 10)
    end

    test "run_logs/1 is the 500-entry tail it always was" do
      assert :ok = ProjectionStore.apply_events(log_events("run-default", 505))

      assert {:ok, %{count: 500, limit: 500, truncated: true, omitted_entries: 5} = default} =
               ProjectionStore.run_logs("run-default")

      assert {:ok, ^default} = ProjectionStore.run_logs("run-default", limit: 500)
      assert hd(default.entries).content == "line-6"
    end

    test "omitted_entries adds what the store's own window dropped to what the tail cut" do
      big = String.duplicate("x", 400_000)

      # three 400 kB entries are more than the 1 MiB the store keeps: the oldest is evicted
      assert :ok = ProjectionStore.apply_events(log_events("run-window", 3, &("#{&1}" <> big)))

      assert {:ok, %{count: 2, truncated: true, omitted_entries: 1, omitted_bytes: evicted}} =
               ProjectionStore.run_logs("run-window")

      assert evicted > 0

      assert {:ok,
              %{count: 1, limit: 1, truncated: true, omitted_entries: 2, omitted_bytes: ^evicted}} =
               ProjectionStore.run_logs("run-window", limit: 1)
    end

    test "a limit that is not an integer in 1..max, or an option it does not know, raises" do
      for limit <- [0, -1, 5_001, 1.5, "5", nil] do
        assert_raise ArgumentError, fn -> ProjectionStore.run_logs("run-any", limit: limit) end
      end

      assert_raise ArgumentError, fn -> ProjectionStore.run_logs("run-any", tail: 5) end
    end
  end

  defp assert_replayed_project_registered(project_id, deadline_ms \\ nil) do
    deadline_ms = deadline_ms || System.monotonic_time(:millisecond) + 1_000

    receive do
      {:projection_event, %{event_type: "ProjectRegistered", data: data}} ->
        if (Map.get(data, :project_id) || Map.get(data, "project_id")) == project_id do
          :ok
        else
          assert_replayed_project_registered(project_id, deadline_ms)
        end

      {:projection_event, _event} ->
        assert_replayed_project_registered(project_id, deadline_ms)
    after
      max(deadline_ms - System.monotonic_time(:millisecond), 0) ->
        flunk("expected replayed ProjectRegistered for #{project_id}")
    end
  end

  # The events that leave `task_id` `in_progress`, bound to `run_id`.
  defp in_progress_task_events(project_id, {task_id, run_id}) do
    [
      %{
        event_type: "TaskCreated",
        payload: %{
          task_id: task_id,
          project_id: project_id,
          title: "t",
          status: "open",
          task_type: "ops"
        }
      },
      %{
        event_type: "TaskApproved",
        payload: %{
          task_id: task_id,
          run_id: run_id,
          approval_id: "approval-#{task_id}",
          approved_by: "tester",
          approved_at: "2026-08-10T00:00:00Z",
          workflow_snapshot: nil
        }
      },
      %{
        event_type: "TaskDispatched",
        payload: %{task_id: task_id, run_id: run_id, approval_id: "approval-#{task_id}"}
      }
    ]
  end
end
