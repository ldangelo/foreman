defmodule ForemanServer.TaskDependencyGuardTest do
  @moduledoc """
  `task.create` has always accepted a `dependencies` list, the aggregate has
  always stored it, and `TaskCreated` has always carried it — but nothing ever
  read it. `Task.require_dispatchable/1` (`task.ex:461-470`) matches only
  `status`, `run_id` and `approval_id`, so a task declaring dependencies
  approved and dispatched immediately regardless of whether any dependency had
  finished. The field was inert for its entire life while reading, to anyone
  grepping for it, as a working feature.

  `ProjectionStore` compounded it by dropping the field on `TaskCreated`, so no
  cross-task reader could have seen it even had one existed.

  These tests pin the guard at the approval boundary — the transition that
  triggers dispatch, and therefore the last point a declared dependency can
  change the outcome. They deliberately do NOT pin a dependency DAG: there is no
  ordering, no cycle detection, and no automatic dispatch when the final
  dependency closes. An operator re-approves once the dependencies are closed.
  """
  use ExUnit.Case, async: false

  alias ForemanServer.CommandGateway
  alias ForemanServer.ProjectionStore

  setup do
    # `TaskApproved` projections trigger a real run through the Dispatcher,
    # which races fixture cleanup. Same isolation the existing approval tests in
    # command_gateway_test.exs use.
    assert :ok =
             Supervisor.terminate_child(
               ForemanServer.Application,
               ForemanServer.Workflow.Dispatcher
             )

    on_exit(fn ->
      ForemanServer.TestSupport.DispatcherRestart.restart!()
    end)

    :ok
  end

  defp seed_task(task_id, status, opts \\ []) do
    payload =
      %{
        task_id: task_id,
        project_id: "project-dep",
        title: task_id,
        status: status,
        task_type: "task"
      }
      |> then(fn p ->
        case Keyword.fetch(opts, :dependencies) do
          {:ok, deps} -> Map.put(p, :dependencies, deps)
          :error -> p
        end
      end)

    assert :ok = ProjectionStore.apply_events([%{event_type: "TaskCreated", payload: payload}])
  end

  defp approve(task_id) do
    CommandGateway.dispatch_operator(
      %{
        command_id: "cid-#{System.unique_integer([:positive])}",
        aggregate_id: "task:#{task_id}",
        type: "task.approve",
        payload: %{task_id: task_id}
      },
      CommandGateway.Caller.operator()
    )
  end

  describe "the projection carries dependencies" do
    test "a dependency list survives TaskCreated into the read model" do
      # The guard cannot work at all if this regresses, and it regressed by
      # OMISSION once already — the field was on the event and simply not
      # copied, which no test noticed because nothing read it.
      seed_task("dep-carrier", "open", dependencies: ["dep-a", "dep-b"])

      assert %{dependencies: ["dep-a", "dep-b"]} = ProjectionStore.task_projection("dep-carrier")
    end

    test "a task declaring no dependencies projects an empty list, not nil" do
      seed_task("dep-none", "open")

      assert %{dependencies: []} = ProjectionStore.task_projection("dep-none")
    end

    test "a non-list value is PRESERVED, never flattened to the empty list" do
      # The bug this replaced: `event.dependencies || []` returned `[]` for
      # `false` exactly as it did for `nil` (AGENTS.md §5.4b), so a malformed
      # declaration reached the guard as "no dependencies" and approval
      # dispatched with no checks whatsoever.
      seed_task("dep-malformed", "open", dependencies: false)

      assert %{dependencies: false} = ProjectionStore.task_projection("dep-malformed")
    end
  end

  describe "a non-list dependencies value" do
    test "is refused by task.create at the envelope boundary" do
      assert {:error, {:invalid_envelope, :invalid_dependencies}} =
               CommandGateway.dispatch_operator(
                 %{
                   command_id: "cid-bad-deps-#{System.unique_integer([:positive])}",
                   aggregate_id: "task:dep-bad-create",
                   type: "task.create",
                   payload: %{
                     task_id: "dep-bad-create",
                     project_id: "project-dep",
                     title: "bad",
                     task_type: "task",
                     dependencies: false
                   }
                 },
                 CommandGateway.Caller.operator()
               )
    end

    test "an absent declaration is still accepted, since absent is not malformed" do
      # The validation must reject only a PRESENT non-list. Rejecting absence
      # would break every task ever created, which is nearly all of them.
      refute match?(
               {:error, {:invalid_envelope, :invalid_dependencies}},
               CommandGateway.dispatch_operator(
                 %{
                   command_id: "cid-no-deps-#{System.unique_integer([:positive])}",
                   aggregate_id: "task:dep-absent-create",
                   type: "task.create",
                   payload: %{
                     task_id: "dep-absent-create",
                     project_id: "project-dep",
                     title: "fine",
                     task_type: "task"
                   }
                 },
                 CommandGateway.Caller.operator()
               )
             )
    end

    test "refuses the approval when it is already in the store from a historical event" do
      # `task.create` now rejects these, but events written before that
      # validation existed keep theirs. The read model cannot raise on replay —
      # `ProjectionStore.init/1` rebuilds from the event log, so one bad
      # historical event would become an application boot failure (the
      # WorkerStdout lesson). The approval refuses instead, containing the blast
      # radius to the one task while still refusing to dispatch unchecked.
      seed_task("dep-waiter-malformed", "open", dependencies: false)

      assert {:error, {:task_dependencies_malformed, false}} =
               approve("dep-waiter-malformed")
    end
  end

  describe "approval is refused while a dependency is unfinished" do
    test "an in_progress dependency blocks approval and is named" do
      seed_task("dep-running", "in_progress")
      seed_task("dep-waiter", "open", dependencies: ["dep-running"])

      assert {:error, {:task_dependencies_unsatisfied, [{"dep-running", "in_progress"}]}} =
               approve("dep-waiter")
    end

    test "an open dependency blocks approval" do
      seed_task("dep-open", "open")
      seed_task("dep-waiter-2", "open", dependencies: ["dep-open"])

      assert {:error, {:task_dependencies_unsatisfied, [{"dep-open", "open"}]}} =
               approve("dep-waiter-2")
    end

    test "a FAILED dependency blocks approval" do
      # `failed` is terminal but did not produce the work this task depends on.
      # Treating "terminal" as "satisfied" would dispatch against a dependency
      # that never delivered — the plausible-looking success this repo forbids.
      seed_task("dep-failed", "failed")
      seed_task("dep-waiter-3", "open", dependencies: ["dep-failed"])

      assert {:error, {:task_dependencies_unsatisfied, [{"dep-failed", "failed"}]}} =
               approve("dep-waiter-3")
    end

    test "a blocked dependency blocks approval" do
      seed_task("dep-blocked", "blocked")
      seed_task("dep-waiter-4", "open", dependencies: ["dep-blocked"])

      assert {:error, {:task_dependencies_unsatisfied, [{"dep-blocked", "blocked"}]}} =
               approve("dep-waiter-4")
    end

    test "every unsatisfied dependency is reported, in declaration order" do
      # Reporting only the first would make the operator re-approve once per
      # dependency to discover them all.
      seed_task("dep-m1", "open")
      seed_task("dep-m2", "closed")
      seed_task("dep-m3", "in_progress")
      seed_task("dep-waiter-5", "open", dependencies: ["dep-m1", "dep-m2", "dep-m3"])

      assert {:error,
              {:task_dependencies_unsatisfied, [{"dep-m1", "open"}, {"dep-m3", "in_progress"}]}} =
               approve("dep-waiter-5")
    end
  end

  describe "absent versus malformed, distinguished" do
    test "an unknown dependency id reports :not_found, not a status" do
      # AGENTS.md §5.3: a missing id is a typo or a task never created, which
      # needs a different operator action from "present but unfinished".
      seed_task("dep-waiter-6", "open", dependencies: ["never-created"])

      assert {:error, {:task_dependencies_unsatisfied, [{"never-created", :not_found}]}} =
               approve("dep-waiter-6")
    end

    test "a malformed dependency id is reported, never skipped" do
      # Skipping it would make `dependencies: [nil]` approve as though nothing
      # were declared — reintroducing the exact silent inertness this guard
      # closes, but only for malformed input.
      seed_task("dep-waiter-7", "open", dependencies: [nil, ""])

      assert {:error, {:task_dependencies_unsatisfied, [{nil, :malformed}, {"", :malformed}]}} =
               approve("dep-waiter-7")
    end
  end

  describe "approval proceeds when the declaration is satisfiable" do
    # These assert the EXACT error from the stage AFTER the guard, not merely
    # the absence of a dependency error. `refute match?({:error,
    # {:task_dependencies_unsatisfied, _}}, ...)` would also pass if approval
    # broke for some unrelated reason, which is the failure mode worth pinning:
    # the guard must let satisfiable work THROUGH, not just decline to be the
    # thing that stopped it.
    #
    # `{:ok, _}` is unreachable in this fixture and asserting it would be
    # wrong: `seed_task/3` writes directly to the projection store, so the task
    # has no event stream and no workflow snapshot. Approval therefore reaches
    # workflow loading and stops there. That error IS the proof of passage —
    # it originates strictly downstream of `validate_aggregate_id/1`.
    @past_the_guard {:error, {:workflow_load_failed, "task", {:workflow_not_loaded, "task.yaml"}}}

    test "a closed dependency does not block approval" do
      seed_task("dep-done", "closed")
      seed_task("dep-waiter-8", "open", dependencies: ["dep-done"])

      assert @past_the_guard = approve("dep-waiter-8")
    end

    test "all-closed dependencies do not block approval" do
      seed_task("dep-c1", "closed")
      seed_task("dep-c2", "closed")
      seed_task("dep-waiter-9", "open", dependencies: ["dep-c1", "dep-c2"])

      assert @past_the_guard = approve("dep-waiter-9")
    end

    test "a task declaring no dependencies is unaffected" do
      # The guard must be inert for the overwhelmingly common case. Every
      # existing approval test in command_gateway_test.exs is this case, so a
      # regression here would break approval outright.
      seed_task("dep-waiter-10", "open")

      assert @past_the_guard = approve("dep-waiter-10")
    end
  end

  describe "an idempotent approval retry is not re-judged" do
    test "a committed approval_id bypasses the guard even once a dependency reopens" do
      # The module docstring promises a re-sent command_id succeeds "even if the
      # assets have since changed", and a dependency's status is such an asset:
      # approve while it is closed, let `task.retry` return it to `open`, then
      # re-send the original command after a network failure. Judging that
      # retry would report a failure that never happened — the approval is
      # already committed and the dispatch is deduplicated by command_id.
      # The approval_id must arrive on `TaskApproved`, not `TaskCreated` —
      # `EventCodec` rejects undeclared fields, so seeding it on creation
      # raises. That rejection is the §5.4 boundary doing its job; the first
      # draft of this test fabricated an impossible event and the codec caught
      # it.
      seed_task("dep-waiter-retry", "open", dependencies: ["dep-reopened"])

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskApproved",
                   payload: %{
                     task_id: "dep-waiter-retry",
                     approval_id: "cid-committed-approval",
                     approved_by: "operator",
                     approved_at: "2026-08-30T00:00:00Z",
                     run_id: "run-dep-retry",
                     workflow_snapshot: %{}
                   }
                 }
               ])

      # The dependency reopens only AFTER the approval committed — the exact
      # asset change the docstring's promise covers.
      seed_task("dep-reopened", "open")

      retry =
        CommandGateway.dispatch_operator(
          %{
            command_id: "cid-committed-approval",
            aggregate_id: "task:dep-waiter-retry",
            type: "task.approve",
            payload: %{task_id: "dep-waiter-retry"}
          },
          CommandGateway.Caller.operator()
        )

      refute match?({:error, {:task_dependencies_unsatisfied, _}}, retry)
    end

    test "a DIFFERENT command_id on a task that HAS a committed approval is still judged" do
      # The task must actually carry a committed approval_id, or this proves
      # nothing. An earlier version seeded `approval_id == nil` and so only
      # exercised ordinary blocking: a bug that bypassed the guard for any
      # previously-approved task would have passed it, because a nil approval_id
      # is not "previously approved" either. The bypass must key on EQUALITY
      # with this command's id, not on the presence of some approval.
      seed_task("dep-waiter-new", "open", dependencies: ["dep-open-2"])

      assert :ok =
               ProjectionStore.apply_events([
                 %{
                   event_type: "TaskApproved",
                   payload: %{
                     task_id: "dep-waiter-new",
                     approval_id: "cid-some-earlier-approval",
                     approved_by: "operator",
                     approved_at: "2026-08-30T00:00:00Z",
                     run_id: "run-dep-new",
                     workflow_snapshot: %{}
                   }
                 }
               ])

      seed_task("dep-open-2", "open")

      # `approve/1` mints a fresh command_id, so this is a NEW approval attempt
      # on a task whose committed approval_id belongs to a different command.
      assert {:error, {:task_dependencies_unsatisfied, [{"dep-open-2", "open"}]}} =
               approve("dep-waiter-new")
    end
  end

  describe "the guard runs after envelope validation, not before" do
    test "a nonexistent task still reports :task_not_found" do
      # Ordering matters: dependency state is meaningless for a task that does
      # not exist, and reporting unsatisfied dependencies there would mask a
      # typo in the task id itself.
      assert {:error, {:task_not_found, "no-such-task"}} = approve("no-such-task")
    end

    test "a mismatched aggregate_id still reports the envelope error" do
      seed_task("dep-waiter-11", "open", dependencies: ["dep-open"])

      assert {:error, {:invalid_envelope, :aggregate_id_mismatch}} =
               CommandGateway.dispatch_operator(
                 %{
                   command_id: "cid-env",
                   aggregate_id: "task:wrong",
                   type: "task.approve",
                   payload: %{task_id: "dep-waiter-11"}
                 },
                 CommandGateway.Caller.operator()
               )
    end
  end
end
