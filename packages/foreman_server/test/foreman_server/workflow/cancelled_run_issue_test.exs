defmodule ForemanServer.Workflow.CancelledRunIssueTest do
  @moduledoc """
  foreman-gxxd5: cancelling a run that holds its issue hands the issue back to the task provider
  (`fail`; Beads: `blocked`), as a failed run does.

  A cancelled run's executor stops without touching the provider, so the issue stayed
  `in_progress`. The next boot reopened it as an orphan, and `BeadsWatcher` read that reopen as the
  operator's retry: a task the operator had cancelled ran again unasked.

  Real here: the live `Dispatcher` (admission, the cancel's intent, the acknowledgement), a
  `RunExecutor` that claims the bead through the fake provider and then waits in its phase, the
  command gateway, the aggregates, `BootReconciliation` and `BeadsWatcher.process_line/2`. The
  worker ends the phase once the operator's cancel is recorded on `RunControl`, as the harness
  does when the Dispatcher cancels the agent.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag timeout: 120_000

  import ExUnit.CaptureLog

  alias ForemanServer.{Aggregate, CommandGateway, CommandRouter, EventStore, ProjectionStore}
  alias ForemanServer.Aggregates.RunSlots
  alias ForemanServer.Idempotency.KeyStore
  alias ForemanServer.Idempotency.Reconcilers.TaskProvider, as: TaskProviderEffect
  alias ForemanServer.TaskProvider.Registry, as: TaskProviderRegistry
  alias ForemanServer.TaskProviders.BeadsWatcher

  alias ForemanServer.TestSupport.{
    DispatcherRestart,
    Eventually,
    FakeTaskProvider,
    KeyStoreReset,
    MeckScope,
    RunSlotsReset,
    TestApplication,
    UniqueIds
  }

  alias ForemanServer.Workflow.{BootReconciliation, RunExecutor, RunSupervisor}

  @actor "foreman-runner"
  @cache_name :foreman_server_json_schema_cache
  @await_ms 15_000
  # The hand-back runs in a process of its own that nothing waits for. A call that must happen is
  # awaited; one that must NOT happen is looked for after this pause.
  @hand_back_pause_ms 250

  # The phase worker of `Overwatch.start_phase/2` (the protocol `RunExecutorTaskEffectsTest.Worker`
  # follows): activate handshake, then it works until the run is cancelled. The harness answers
  # `RunControl.cancel_agent/1` with an error result and the executor folds it by the cancel intent
  # the Dispatcher recorded.
  defmodule Worker do
    @moduledoc false
    use GenServer

    alias ForemanServer.Overwatch.WorkerProtocol
    alias ForemanServer.RunControl
    alias ForemanServer.Workflow.RunExecutor

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_info({:overwatch_activate, _worker_id, _run_id, parent}, state) do
      send(parent, {:overwatch_activated, self()})
      send(self(), :poll)
      {:noreply, state}
    end

    def handle_info(:poll, state) do
      run_id = Keyword.fetch!(state, :run_id)

      cond do
        RunControl.intent(run_id) == :cancel ->
          _ =
            WorkerProtocol.emit(:worker_exited, %{
              worker_id: Keyword.fetch!(state, :worker_id),
              run_id: run_id
            })

          case Keyword.get(state, :result_recipient) do
            pid when is_pid(pid) -> send(pid, {:worker_result, {:error, :cancelled}})
            _ -> :ok
          end

          {:stop, :normal, state}

        # The test ended and took the executor with it.
        RunExecutor.pid_for(run_id) == nil ->
          {:stop, :normal, state}

        true ->
          Process.send_after(self(), :poll, 20)
          {:noreply, state}
      end
    end

    def handle_info(_msg, state), do: {:noreply, state}
  end

  defmodule BackendAdapter do
    @moduledoc false
    @behaviour ForemanServer.AgentRuntime.BackendAdapter

    @impl true
    def name, do: :pi

    @impl true
    def capabilities,
      do: %{
        type: :cli,
        strengths: [:workflow_execution],
        weaknesses: [:none],
        supported_contexts: [:implement, :test]
      }

    @impl true
    def available?, do: true

    @impl true
    def execute(_request, _opts), do: {:ok, "artifact", %{}}
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Application.ensure_all_started(:eventstore)

    ensure_started({Phoenix.PubSub, name: ForemanServer.PubSub}, ForemanServer.PubSub)
    ensure_started(ForemanServerWeb.Presence, ForemanServerWeb.Presence)
    ensure_started(ForemanServer.EventStore, ForemanServer.EventStore)
    ensure_started(ForemanServer.ProjectionStore, ForemanServer.ProjectionStore)
    ensure_started(ForemanServer.Aggregator, ForemanServer.Aggregator)

    ensure_started(
      {Elixir.Registry, keys: :unique, name: ForemanServer.RunExecutorRegistry},
      ForemanServer.RunExecutorRegistry
    )

    ensure_started(ForemanServer.CommandRouter, ForemanServer.CommandRouter)

    ensure_started(
      ForemanServer.AgentRuntime.AdapterCatalog,
      ForemanServer.AgentRuntime.AdapterCatalog
    )

    ensure_started(
      ForemanServer.AgentRuntime.InvocationSupervisor,
      ForemanServer.AgentRuntime.InvocationSupervisor
    )

    ensure_started(ForemanServer.TaskProvider.Registry, ForemanServer.TaskProvider.Registry)
    ensure_started(ForemanServer.Agents.JidoShellRunner, ForemanServer.Agents.JidoShellRunner)
    ensure_started(ForemanServer.Overwatch, ForemanServer.Overwatch)

    # A passthrough mock: no expectation means the real `RunSupervisor`. Only the tests that need
    # a run admitted without an executor give it one, and `restore_on_exit!/1` takes it away again.
    MeckScope.new_once!([RunSupervisor])

    previous = ForemanServer.AgentRuntime.AdapterCatalog.routing_snapshot()

    for %{adapter: module} <- previous do
      _ = ForemanServer.AgentRuntime.AdapterCatalog.unregister(module)
    end

    {:ok, _} = ForemanServer.AgentRuntime.register_adapter(BackendAdapter)

    on_exit(fn ->
      _ = ForemanServer.AgentRuntime.AdapterCatalog.unregister(BackendAdapter)

      for %{adapter: module} <- previous do
        _ = ForemanServer.AgentRuntime.register_adapter(module)
      end
    end)

    :ok
  end

  setup do
    previous_provider = Application.get_env(:foreman_server, :task_provider, [])
    previous_worker = Application.get_env(:foreman_server, :worker_adapter)

    Application.put_env(
      :foreman_server,
      :task_provider,
      actor: @actor,
      accepted_contract_versions: ["br.capabilities.v1"],
      providers: []
    )

    Application.put_env(:foreman_server, :worker_adapter, Worker)

    # The app Dispatcher must be the real, subscribed one, over a projection with nothing of
    # another module in it: a run the projection still showed would be re-admitted by the replay.
    DispatcherRestart.restart!()
    RunSlotsReset.reset!()
    TestApplication.reset_application_child!(TaskProviderRegistry)
    KeyStoreReset.reset!()
    MeckScope.restore_on_exit!([RunSupervisor])
    start_supervised!(FakeTaskProvider)
    ensure_cache_stub!()

    # The boot pass `init/1` runs has finished once the process answers.
    ensure_started(BootReconciliation, BootReconciliation)
    _ = :sys.get_state(BootReconciliation)

    on_exit(fn ->
      terminate_run_executors()
      Application.put_env(:foreman_server, :task_provider, previous_provider)

      case previous_worker do
        nil -> Application.delete_env(:foreman_server, :worker_adapter)
        adapter -> Application.put_env(:foreman_server, :worker_adapter, adapter)
      end

      KeyStoreReset.reset!()
      DispatcherRestart.restart!()
    end)

    :ok
  end

  describe "a run cancelled while it holds its bead" do
    test "hands the bead back once, as blocked, and the task is failed" do
      world = world("running")

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        task = approve_task!(world, "running")

      await_held(world, task)

      cancel!(run_id)

      settled = await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      assert settled.failure_reason == "run_cancelled"
      assert settled.run_id == run_id

      await_issue(world.db, bead_id, "blocked")
      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:fail, bead_id}]

      assert {:ok, :completed} =
               KeyStore.status(TaskProviderEffect.key(run_id, :fail, bead_id))
    end

    test "the next boot does not reopen it, and BeadsWatcher does not retry the task" do
      world = world("chain")
      %{bead_id: bead_id, task_id: task_id, run_id: run_id} = task = approve_task!(world, "chain")
      await_held(world, task)

      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      await_issue(world.db, bead_id, "blocked")

      # The next boot's orphan scan: no active run holds the bead, which is `blocked` rather than
      # `in_progress`, so it is left alone.
      assert :ok = BootReconciliation.reconcile()
      assert FakeTaskProvider.status(world.db, bead_id) == "blocked"
      refute {:reopen, bead_id} in FakeTaskProvider.calls(world.db)

      # The watcher rescans every bead line on every trigger. Whatever touches the bead next stamps
      # a newer `updated_at`, and a line that reads `open` after the failure is the operator's retry:
      # this one reads `blocked`, so the task is reconciled and no second run is approved.
      line =
        bead_line(bead_id, FakeTaskProvider.status(world.db, bead_id), after_last_event(task_id))

      assert :reconciled =
               BeadsWatcher.process_line(%BeadsWatcher{project_id: world.project_id}, line)

      assert approved_run_ids(task_id) == [run_id]
    end

    test "does not hand it back again when the run's own failure already did" do
      world = world("failed-first")

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        task = approve_task!(world, "failed-first")

      await_held(world, task)

      # The executor's failure path hands the bead back (attempt 1 of `fail`) before it dispatches
      # `run.fail`; a cancel that lands in between ends a run that already did.
      assert {:ok, _} =
               TaskProviderEffect.run(run_id, world.project_id, :fail, bead_id, fn ->
                 RunExecutor.fail(world.project_id, bead_id, run_id, %{reason: "phase failed"})
               end)

      log =
        capture_log([level: :warning], fn ->
          cancel!(run_id)
          settled = await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))

          assert :not_held = RunExecutor.fail_cancelled(settled, run_id)
          Process.sleep(@hand_back_pause_ms)
        end)

      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:fail, bead_id}]
      assert FakeTaskProvider.status(world.db, bead_id) == "blocked"
      refute log =~ "failed handing back"
    end

    test "leaves a bead its own completion closed as it is" do
      world = world("completed-first")

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        task = approve_task!(world, "completed-first")

      await_held(world, task)

      # `complete/5` is the keyed effect itself (`claim/4` is too); only `fail/4` is wrapped by its caller.
      assert {:ok, _} = RunExecutor.complete(world.project_id, bead_id, run_id, "/artifacts/a.md")

      cancel!(run_id)
      settled = await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))

      assert :not_held = RunExecutor.fail_cancelled(settled, run_id)
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:complete, bead_id}]
      assert FakeTaskProvider.status(world.db, bead_id) == "closed"
    end

    test "an ad-hoc task has no issue to hand back" do
      world = world("adhoc")
      %{task_id: task_id, run_id: run_id} = approve_task!(world, "adhoc", tracked: false)
      await_running(run_id)

      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == []
      assert task_provider_keys() == []
    end
  end

  describe "a run cancelled while its claim is in flight" do
    test "the executor hands the bead back itself once the claim settles, exactly once" do
      world = world("claim-race")
      FakeTaskProvider.gate(world.db, :claim, self())

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} = approve_task!(world, "claim-race")
      assert_receive {:gated, :claim, claim_pid}, @await_ms

      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      # The hand-back that ran meanwhile found nothing held: the claim effect has not completed.
      Process.sleep(@hand_back_pause_ms)
      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}]

      FakeTaskProvider.release(claim_pid)

      await_issue(world.db, bead_id, "blocked")
      Process.sleep(@hand_back_pause_ms)
      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:fail, bead_id}]
      assert ProjectionStore.task_projection(task_id).status == "failed"

      assert {:ok, :completed} =
               KeyStore.status(TaskProviderEffect.key(run_id, :fail, bead_id))
    end

    test "BootReconciliation's hand-back landing after the claim still hands back exactly once" do
      world = world("claim-race-late")
      FakeTaskProvider.gate(world.db, :claim, self())

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        approve_task!(world, "claim-race-late")

      assert_receive {:gated, :claim, claim_pid}, @await_ms

      cancel!(run_id)
      settled = await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))

      FakeTaskProvider.release(claim_pid)
      await_issue(world.db, bead_id, "blocked")

      # The boot-side hand-back arriving after the claim and the executor's own: the same key.
      assert :not_held = RunExecutor.fail_cancelled(settled, run_id)
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:fail, bead_id}]
    end

    test "the durable ack alone is enough: with the cancel intent gone, the next boot leaves it blocked" do
      world = world("claim-race-ack")
      FakeTaskProvider.gate(world.db, :claim, self())

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        approve_task!(world, "claim-race-ack")

      assert_receive {:gated, :claim, claim_pid}, @await_ms

      # The acknowledgement lands BEFORE the claim completes, and `RunControl`'s cache forgets the
      # intent (it is wiped on terminate/resume): only the task projection says the run was cancelled.
      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      ForemanServer.RunControl.clear(run_id)
      assert ForemanServer.RunControl.intent(run_id) == nil

      FakeTaskProvider.release(claim_pid)
      await_issue(world.db, bead_id, "blocked")
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}, {:fail, bead_id}]

      assert :ok = BootReconciliation.reconcile()
      assert FakeTaskProvider.status(world.db, bead_id) == "blocked"
      refute {:reopen, bead_id} in FakeTaskProvider.calls(world.db)
    end

    test "a hand-back whose provider call exits is logged and leaves the cancel flow alone" do
      world = world("claim-race-exit")
      FakeTaskProvider.gate(world.db, :claim, self())
      # The Beads lease timing out exits the provider call's GenServer call.
      FakeTaskProvider.script(world.db, :fail, [{:exit, :lease_timeout}])

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} =
        approve_task!(world, "claim-race-exit")

      assert_receive {:gated, :claim, claim_pid}, @await_ms

      log =
        capture_log([level: :error], fn ->
          cancel!(run_id)
          await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
          FakeTaskProvider.release(claim_pid)

          Eventually.await(
            fn -> {:fail, bead_id} in FakeTaskProvider.calls(world.db) end,
            timeout: @await_ms,
            interval: 25,
            message: "the executor's hand-back to reach the provider"
          )

          Process.sleep(@hand_back_pause_ms)
        end)

      assert log =~ "after a cancel during its claim failed"
      assert log =~ "lease_timeout"

      # The documented limit: nothing handed the bead back, so it stays in_progress.
      assert FakeTaskProvider.status(world.db, bead_id) == "in_progress"
      assert ProjectionStore.task_projection(task_id).status == "failed"

      Eventually.await(
        fn -> match?(%{status: "cancelled"}, ProjectionStore.run(run_id)) end,
        timeout: @await_ms,
        interval: 25,
        message: "run #{run_id} to stay cancelled"
      )
    end

    test "without a cancel intent the claim is not followed by a hand-back" do
      world = world("claim-no-cancel")
      FakeTaskProvider.gate(world.db, :claim, self())

      %{bead_id: bead_id, run_id: run_id} = task = approve_task!(world, "claim-no-cancel")
      assert_receive {:gated, :claim, claim_pid}, @await_ms

      FakeTaskProvider.release(claim_pid)
      await_held(world, task)
      await_running(run_id)
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == [{:claim, bead_id}]
      assert FakeTaskProvider.status(world.db, bead_id) == "in_progress"
    end
  end

  describe "a run cancelled before it claimed anything" do
    test "an admitted run no executor started leaves its bead as it is" do
      stub_run_supervisor!()
      world = world("unclaimed")
      %{bead_id: bead_id, task_id: task_id, run_id: run_id} = approve_task!(world, "unclaimed")
      assert_receive {:run_started, ^run_id, _opts}, @await_ms

      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == []
      assert FakeTaskProvider.status(world.db, bead_id) == "open"
    end

    test "a run still waiting for a run slot leaves its bead as it is" do
      stub_run_supervisor!()
      world = world("queued")
      set_project_limit!(world.project_id, 1)

      holder = approve_task!(world, "holder")
      assert_receive {:run_started, holder_run_id, _opts}, @await_ms
      assert holder_run_id == holder.run_id

      %{bead_id: bead_id, task_id: task_id, run_id: run_id} = approve_task!(world, "waiting")

      Eventually.await(
        fn -> run_id in waiter_ids(world.project_id) end,
        timeout: @await_ms,
        message: "the second run to wait for the slot"
      )

      cancel!(run_id)
      await_task(task_id, "the cancel to settle the task", &(&1.status == "failed"))
      Process.sleep(@hand_back_pause_ms)

      assert FakeTaskProvider.calls(world.db) == []
      assert FakeTaskProvider.status(world.db, bead_id) == "open"

      # The run holding the slot is untouched by it.
      assert ProjectionStore.task_projection(holder.task_id).status == "in_progress"
    end
  end

  # --- worlds ---

  # A project bound to the fake provider (through the real `project.register` command and the
  # registry the project projector would feed).
  defp world(label) do
    project_id = "project-#{label}-#{System.unique_integer([:positive])}"
    db = "/abs/cancelled-run-issue/#{project_id}.db"

    dispatch_system!("project.register", "project:#{project_id}", %{
      project_id: project_id,
      name: project_id,
      path: System.tmp_dir!(),
      task_provider: %{
        provider: FakeTaskProvider.provider_ref(),
        config: %{"database_path" => db}
      }
    })

    assert :ok =
             TaskProviderRegistry.register_for_project(project_id, FakeTaskProvider, %{
               "database_path" => db
             })

    Eventually.await(
      fn -> ProjectionStore.project_projection(project_id) end,
      timeout: @await_ms,
      message: "the project to be projected"
    )

    %{project_id: project_id, db: db}
  end

  # A bead-backed task as `BeadsWatcher` creates it (task id `beads:<project>:<bead>`, the bead as
  # its `external_id`) and its approval, which the live Dispatcher takes from there: admission, a
  # slot, and (unless `RunSupervisor` is stubbed) an executor running the one-phase workflow.
  defp approve_task!(%{project_id: project_id, db: db}, label, opts \\ []) do
    bead_id = "bead-#{label}-#{System.unique_integer([:positive])}"
    task_id = "beads:#{project_id}:#{bead_id}"
    run_id = UniqueIds.unique_run_id(label)
    approval_id = "approval-#{run_id}"

    artifact_dir = Path.join(System.tmp_dir!(), "cancelled-run-issue-#{run_id}")
    File.mkdir_p!(artifact_dir)
    on_exit(fn -> File.rm_rf(artifact_dir) end)

    snapshot = %{
      phases: [
        %{
          name: :implement,
          artifact_template: %{path: Path.join([artifact_dir, "{run_id}-{task_id}.md"])},
          context: %{"script_key" => run_id}
        }
      ],
      worktree: %{enabled: false}
    }

    FakeTaskProvider.put_issue(db, bead_id, "open")

    dispatch_system!("task.create", "task:#{task_id}", %{
      task_id: task_id,
      external_id: bead_id,
      project_id: project_id,
      task_type: "implement",
      title: "cancelled #{bead_id}",
      provider_tracked: Keyword.get(opts, :tracked, true)
    })

    dispatch_system!("task.approve", "task:#{task_id}", %{
      task_id: task_id,
      approval_id: approval_id,
      approved_by: "cancelled-run-issue-test",
      approved_at: "2026-08-06T00:00:00Z",
      run_id: run_id,
      workflow_snapshot: snapshot
    })

    %{bead_id: bead_id, task_id: task_id, run_id: run_id}
  end

  # The run's executor has claimed the bead and its claim is settled: the run holds the bead.
  defp await_held(%{db: db}, %{bead_id: bead_id, run_id: run_id}) do
    Eventually.await(
      fn ->
        KeyStore.status(TaskProviderEffect.key(run_id, :claim, bead_id)) == {:ok, :completed}
      end,
      timeout: @await_ms,
      interval: 25,
      message: "the run #{run_id} to claim #{bead_id}"
    )

    assert FakeTaskProvider.status(db, bead_id) == "in_progress"
  end

  # The run's executor is underway: its phase has started.
  defp await_running(run_id) do
    Eventually.await(
      fn -> match?(%{status: "in_progress"}, ProjectionStore.run(run_id)) end,
      timeout: @await_ms,
      interval: 25,
      message: "run #{run_id} to start its phase"
    )
  end

  # The Dispatcher admits the run and "starts" it, but nothing runs: no executor, so nothing claims.
  defp stub_run_supervisor! do
    test = self()

    :meck.expect(RunSupervisor, :start_run, fn run_id, _task, opts ->
      send(test, {:run_started, run_id, opts})
      {:ok, :child}
    end)

    :meck.expect(RunSupervisor, :start_run, fn run_id, _task ->
      send(test, {:run_started, run_id, []})
      {:ok, :child}
    end)
  end

  # --- operator and watcher ---

  defp cancel!(run_id) do
    assert {:ok, _} =
             CommandGateway.dispatch_operator(
               %{
                 command_id: "cancel-#{run_id}",
                 aggregate_id: "run:#{run_id}",
                 type: "run.cancel",
                 payload: %{run_id: run_id, reason: "operator cancel"}
               },
               CommandGateway.Caller.operator()
             )
  end

  defp set_project_limit!(project_id, limit) do
    {:ok, _} =
      CommandRouter.dispatch(%{
        aggregate_id: "project:#{project_id}",
        command_id: "limit:#{project_id}:#{limit}",
        type: "project.update",
        payload: %{project_id: project_id, max_concurrent_runs: limit}
      })
  end

  defp bead_line(bead_id, status, updated_at) do
    Jason.encode!(%{
      "id" => bead_id,
      "title" => "A bead whose run was cancelled",
      "status" => status,
      "issue_type" => "task",
      "labels" => ["foreman-exec"],
      "updated_at" => updated_at
    })
  end

  # What `br` stamps on the bead when it is edited now: the wall clock, never earlier than the
  # task's last event.
  defp after_last_event(task_id) do
    last_event_ms = ProjectionStore.task_projection(task_id).last_event_at_ms

    max(System.system_time(:millisecond), last_event_ms + 1)
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.to_iso8601()
  end

  # --- reading state ---

  defp await_task(task_id, what, predicate) do
    Eventually.await(
      fn ->
        case ProjectionStore.task_projection(task_id) do
          nil -> nil
          task -> if(predicate.(task), do: task)
        end
      end,
      timeout: @await_ms,
      interval: 25,
      message: what
    )
  end

  defp await_issue(db, bead_id, status) do
    Eventually.await(
      fn -> FakeTaskProvider.status(db, bead_id) == status end,
      timeout: @await_ms,
      interval: 25,
      message: "#{bead_id} to be #{status} at the provider"
    )
  end

  defp approved_run_ids(task_id) do
    {:ok, events} = EventStore.read_stream_forward("task:" <> task_id, 0, 10_000)

    for %{event_type: "TaskApproved", data: data} <- events, do: Map.fetch!(data, :run_id)
  end

  defp waiter_ids(project_id) do
    {slots, _version} = Aggregate.load(RunSlots, RunSlots.stream_id(project_id))
    Enum.map(slots.waiters, & &1.run_id)
  end

  defp task_provider_keys do
    for status <- [:started, :completed, :failed, :ambiguous],
        key <- KeyStore.list_by_status(status),
        String.starts_with?(key, "effect:task_provider:"),
        do: key
  end

  # --- plumbing ---

  defp dispatch_system!(type, aggregate_id, payload) do
    command_id = "#{type}:#{aggregate_id}:#{System.unique_integer([:positive])}"

    assert {:ok, _} =
             CommandGateway.dispatch_system(%{
               command_id: command_id,
               aggregate_id: aggregate_id,
               type: type,
               payload: payload
             })
  end

  # `reopen` starts the schema cache before it calls the provider; this test does not exercise the
  # Beads adapter, so a stand-in under the cache's name is enough.
  defp ensure_cache_stub! do
    if Process.whereis(@cache_name) == nil do
      start_supervised!(%{
        id: :schema_cache_stub,
        start: {Agent, :start_link, [fn -> :ok end, [name: @cache_name]]}
      })
    end

    :ok
  end

  defp terminate_run_executors do
    case Process.whereis(RunSupervisor) do
      nil ->
        :ok

      supervisor ->
        for {_id, pid, _type, _modules} <- RunSupervisor.which_runs(),
            is_pid(pid),
            do: DynamicSupervisor.terminate_child(supervisor, pid)

        :ok
    end
  end

  defp ensure_started(child_spec, name) do
    if Process.whereis(name) == nil, do: start_supervised!(child_spec)
    :ok
  end
end
