defmodule ForemanServer.Workflow.RunExecutorCommandTest do
  @moduledoc """
  Integration tests for the `command:` phase action and the
  `requiredFile` gate. These tests drive the real `RunExecutor`
  GenServer end-to-end and assert against the bytes captured by the
  test adapter, not against reimplemented helper logic.
  """

  use ExUnit.Case, async: false

  import Mox

  alias ForemanServer.{AgentRuntime, CommandGateway, Identity, ProjectionStore, RunAdmission}
  alias ForemanServer.AgentRuntime.AdapterCatalog
  alias ForemanServer.TaskProvider.Registry, as: TaskProviderRegistry
  alias ForemanServer.TaskProviders.{BeadsAdapter, BrRunnerMock, JsonSchemaCache}
  alias ForemanServer.Workflow.RunExecutor
  alias ForemanServer.TestSupport.{BrFixtures, DispatcherRestart, RunSlotsReset}
  @cache_name :foreman_server_json_schema_cache
  @poll_timeout_ms 8_000

  defmodule LifecycleStore do
    use Agent

    def start_link(opts \\ []) do
      Agent.start_link(fn -> %{} end, Keyword.put_new(opts, :name, __MODULE__))
    end

    def clear do
      Agent.update(__MODULE__, fn _ -> %{} end)
    end

    def put(script_key, data) do
      Agent.update(__MODULE__, &Map.put(&1, script_key, data))
    end

    def test_pid(script_key) do
      Agent.get(__MODULE__, &get_in(&1, [script_key, :test_pid]))
    end

    # Overwatch/LaunchWorker relaunches a worker's supervised process only
    # when it CRASHES (`restart: :transient` plus the exit-reason contract in
    # launch_worker.ex); a clean WorkerExited does not seal the Worker
    # aggregate — only WorkerCrashed/RunCompleted/RunFailed do (see
    # aggregates/worker.ex) — so a crashed worker can still be re-launched
    # for a phase this test already drove. TestWorkerAdapter uses this to
    # detect a duplicate re-launch and avoid re-driving the script.
    def claim_execution(script_key) do
      Agent.get_and_update(__MODULE__, fn state ->
        script = Map.get(state, script_key, %{})

        if Map.get(script, :claimed?, false) do
          {false, state}
        else
          {true, Map.put(state, script_key, Map.put(script, :claimed?, true))}
        end
      end)
    end
  end

  defmodule TestAdapter do
    @behaviour ForemanServer.AgentRuntime.BackendAdapter

    @impl true
    def name, do: :pi

    @impl true
    def capabilities do
      %{
        type: :cli,
        strengths: [:workflow_execution],
        weaknesses: [:none],
        supported_contexts: [:implement, :test, :plan]
      }
    end

    @impl true
    def available?, do: true

    @impl true
    def execute(%{prompt: prompt, context: context}, _opts) do
      # Tests that gate on a relative `required_file` need the file to
      # exist inside the worktree BEFORE the executor runs the post-agent
      # gate. The `write_paths` entry is a list of bare filenames (joined
      # against `working_directory`) the adapter materializes on disk.
      # Materialize BEFORE forwarding `:adapter_execute` so the test
      # process can assert the file's existence on receive without racing
      # the adapter's remaining work.
      working_directory = Map.get(context, "working_directory")
      write_paths = Map.get(context, "write_paths") || []

      if is_binary(working_directory) and working_directory != "" do
        Enum.each(write_paths, fn relative ->
          target = Path.join(working_directory, relative)
          File.mkdir_p!(Path.dirname(target))
          File.write!(target, "gate file materialized by TestAdapter")
        end)
      end

      script_key = Map.fetch!(context, "script_key")

      if pid = LifecycleStore.test_pid(script_key) do
        send(pid, {:adapter_execute, prompt, context})
      end

      {:ok, "artifact body", %{}}
    end
  end

  # Phase execution (LGC-T002/JHA-T002) always routes through
  # Overwatch.start_phase/2, which spawns whatever module
  # `Application.get_env(:foreman_server, :worker_adapter, ...)` names as
  # a supervised worker following the Overwatch worker protocol (see
  # ForemanServer.Overwatch.Adapters.JidoHarnessWorker for the production
  # contract this mirrors): `start_link/1`, reply to the
  # `{:overwatch_activate, worker_id, run_id, parent}` handshake with
  # `{:overwatch_activated, self()}`, run the phase, then report
  # completion with `{:worker_result, result}` sent directly to
  # `opts[:result_recipient]` and stop — exactly what
  # JidoHarnessWorker.handle_info({:agent_done, result}, state) does
  # after a real agent run completes. `TestAdapter` above implements the
  # legacy synchronous `BackendAdapter.execute/2` callback, which this
  # pipeline never calls.
  defmodule TestWorkerAdapter do
    use GenServer

    alias ForemanServer.Overwatch.WorkerProtocol

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_info({:overwatch_activate, _worker_id, _run_id, parent}, state) do
      send(parent, {:overwatch_activated, self()})
      send(self(), :run)
      {:noreply, state}
    end

    def handle_info(:run, state) do
      phase = Keyword.fetch!(state, :phase)
      context = Map.get(phase, :context, %{})
      script_key = Map.fetch!(context, "script_key")

      # See LifecycleStore.claim_execution/1: Overwatch/LaunchWorker
      # re-launches this worker when it CRASHES, and a clean WorkerExited
      # does not seal the Worker aggregate, so the supervisor can still
      # re-launch it for a phase that already delivered its result. Only the
      # first (winning) launch drives the script
      # and reports a result; a duplicate re-launch finishes the
      # handshake quietly — re-sending {:worker_result, ...} would hit a
      # RunExecutor that already moved past this phase and has no
      # catch-all handle_info/2 clause to absorb the stray message.
      # A duplicate re-launch can fire well after its originating test
      # has already finished (LifecycleStore is start_supervised! per
      # test, but Overwatch's crash-loop backoff can delay the retry
      # past that window) — guard against calling a dead Agent.
      claimed? =
        Process.whereis(LifecycleStore) != nil and LifecycleStore.claim_execution(script_key)

      if claimed? do
        result = run_phase(state, context)

        _ =
          WorkerProtocol.emit(:worker_exited, %{
            worker_id: Keyword.fetch!(state, :worker_id),
            run_id: Keyword.fetch!(state, :run_id)
          })

        case Keyword.get(state, :result_recipient) do
          pid when is_pid(pid) -> send(pid, {:worker_result, result})
          _ -> :ok
        end
      else
        _ =
          WorkerProtocol.emit(:worker_exited, %{
            worker_id: Keyword.fetch!(state, :worker_id),
            run_id: Keyword.fetch!(state, :run_id)
          })
      end

      {:stop, :normal, state}
    end

    def handle_info(_msg, state), do: {:noreply, state}

    defp run_phase(state, context) do
      prompt = Keyword.fetch!(state, :prompt)

      # Mirrors TestAdapter.execute/2 above: materialize any relative
      # write_paths inside the worktree BEFORE forwarding :adapter_execute,
      # so the requiredFile gate sees the file on disk.
      working_directory = Map.get(context, "working_directory")
      write_paths = Map.get(context, "write_paths") || []

      if is_binary(working_directory) and working_directory != "" do
        Enum.each(write_paths, fn relative ->
          target = Path.join(working_directory, relative)
          File.mkdir_p!(Path.dirname(target))
          File.write!(target, "gate file materialized by TestWorkerAdapter")
        end)

        # The ensemble skills COMMIT what they write, so a real phase agent
        # routinely leaves nothing in the working tree for the gate to find.
        # `commit?` makes this adapter behave that way.
        if Map.get(context, "commit?") do
          git!(working_directory, ["add", "-A", "--", "docs"])
          git!(working_directory, ["commit", "--no-gpg-sign", "-m", "phase output"])
        end
      end

      env = Keyword.get(state, :env_map) || %{}

      script_key = Map.fetch!(context, "script_key")

      if pid = LifecycleStore.test_pid(script_key) do
        send(pid, {:adapter_execute, prompt, context})
        send(pid, {:adapter_env, env})
        send(pid, {:adapter_launch_opts, state})
      end

      if Map.get(context, "pause_then_fail?") == true and is_binary(working_directory) do
        # An operator pause that lands MID-phase reaches the executor as the
        # agent's death (the dispatcher kills the harness run), with the pause
        # already recorded in `RunControl`. The agent leaves unfinished work
        # behind, uncommitted.
        File.write!(Path.join(working_directory, "partial-work.txt"), "unfinished")
        :ok = ForemanServer.RunControl.request(Keyword.fetch!(state, :run_id), :pause)
        {:error, :agent_interrupted}
      else
        {:ok, "artifact body"}
      end
    end

    defp git!(cwd, args) do
      {_output, 0} = System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true)
      :ok
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:mox)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Application.ensure_all_started(:eventstore)

    ensure_started({Phoenix.PubSub, name: ForemanServer.PubSub}, ForemanServer.PubSub)
    ensure_started(ForemanServerWeb.Presence, ForemanServerWeb.Presence)
    ensure_started(ForemanServer.EventStore, ForemanServer.EventStore)
    ensure_started(ForemanServer.ProjectionStore, ForemanServer.ProjectionStore)
    ensure_started(ForemanServer.Aggregator, ForemanServer.Aggregator)

    ensure_started(
      {Registry, keys: :unique, name: ForemanServer.RunExecutorRegistry},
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

    # Phase execution always routes through Overwatch.start_phase/2
    # (LGC-T002/JHA-T002 — see run_executor.ex execute_agent/4). Overwatch
    # is disabled by default in test config (config/test.exs); this file
    # drives full RunExecutor phases end to end, so it needs the
    # supervisor tree up, mirroring overwatch_test.exs's own opt-in.
    ensure_started(ForemanServer.Overwatch, ForemanServer.Overwatch)

    previous_backend_adapter = previous_backend_adapter()

    ensure_test_adapter_registered(previous_backend_adapter)

    on_exit(fn ->
      restore_backend_adapter(previous_backend_adapter)
    end)

    :ok
  end

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    RunSlotsReset.reset!()

    previous_worker_adapter = Application.get_env(:foreman_server, :worker_adapter)
    Application.put_env(:foreman_server, :worker_adapter, TestWorkerAdapter)

    on_exit(fn ->
      case previous_worker_adapter do
        nil -> Application.delete_env(:foreman_server, :worker_adapter)
        adapter -> Application.put_env(:foreman_server, :worker_adapter, adapter)
      end
    end)

    previous_task_provider = Application.get_env(:foreman_server, :task_provider, [])

    Application.put_env(
      :foreman_server,
      :task_provider,
      actor: "foreman-runner",
      accepted_contract_versions: ["br.capabilities.v1"],
      providers: []
    )

    stop_schema_cache()
    ForemanServer.TestSupport.TestApplication.reset_application_child!(TaskProviderRegistry)
    dispatcher = Process.whereis(ForemanServer.Workflow.Dispatcher)

    if dispatcher do
      :sys.suspend(dispatcher)

      on_exit(fn ->
        DispatcherRestart.restart!()
      end)
    end

    start_supervised!({LifecycleStore, name: LifecycleStore})
    LifecycleStore.clear()

    on_exit(fn ->
      Application.put_env(:foreman_server, :task_provider, previous_task_provider)
      stop_schema_cache()
    end)

    :ok
  end

  test "plan gate captures the document the agent invented and committed, and threads it on" do
    # Regression for run-d6cdefe69706087e6bce5b1a10b95384 and its two
    # predecessors. Foreman computed
    # `PRD-2026-d6cdefe6-implement-durable-run-log-store-for-foreman-run.md`
    # and the agent wrote
    # `PRD-2026-c57dc188-curated-ensemble-workflow-dispatch.md`. Foreman no
    # longer names the file: the gate asks git which document is new in the
    # phase, captures that, and hands it to `create-trd`. The adapter here
    # writes ONLY the invented name, so the phase can complete only if
    # nothing checks a Foreman-computed one.
    #
    # And regression for run-9ff0f0ffc7e5845265d0cdcf8eb0ac2d: phase 1
    # COMMITS its PRD the way the ensemble skills do, which a working-tree
    # scan could not see — the run failed
    # `{:planning_document_absent, "docs/PRD", …}` seconds after the
    # document was committed. Phase 2 leaves its TRD uncommitted, so both
    # halves of the union are exercised in one dispatch.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))
    repo_dir = init_plan_repo!(project_id)

    invented_prd = "docs/PRD/PRD-2026-c57dc188-curated-ensemble-workflow-dispatch.md"
    invented_trd = "docs/TRD/TRD-2026-c57dc188-curated-ensemble-workflow-dispatch.md"

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "plan",
      workflow_digest: "test-digest",
      phases: [
        %{
          name: :create_prd,
          action: :command,
          command: "/skill:ensemble-full-create-prd --foreman",
          required_file: "planning.prd_path",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-create_prd.md"])
          },
          # No `worktree:` block — mirrors plan.yaml, so the executor
          # provisions the default-on worktree and the agent's cwd is that
          # worktree, never the registered checkout.
          context: %{
            "script_key" => "#{script_key}-1",
            "write_paths" => [invented_prd],
            "commit?" => true
          }
        },
        %{
          name: :create_trd,
          action: :command,
          command: "/skill:ensemble-full-create-trd --foreman",
          required_file: "planning.trd_path",
          index: 2,
          phase_id: Identity.phase_id(run_id, 2),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-create_trd.md"])
          },
          context: %{"script_key" => "#{script_key}-2", "write_paths" => [invented_trd]}
        }
      ]
    }

    LifecycleStore.put("#{script_key}-1", %{test_pid: test_pid})
    LifecycleStore.put("#{script_key}-2", %{test_pid: test_pid})

    seed_plan_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path,
      repo_dir
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :claim})
      assert opts == [timeout_ms: 30_000]
      claim_payload_json(task_id)
    end)

    expect(BrRunnerMock, :cmd, 1, fn {:close, %{id: ^task_id}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :close})
      assert opts == [timeout_ms: 30_000]
      close_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    # ---- phase 1: create-prd -------------------------------------------
    assert_receive {:adapter_execute, _prompt, prd_context}, @poll_timeout_ms
    assert_receive {:adapter_env, prd_env}, @poll_timeout_ms

    prd_worktree = prd_env["FOREMAN_WORKTREE_PATH"]
    assert is_binary(prd_worktree) and prd_worktree != ""
    assert prd_context["working_directory"] == prd_worktree

    # Nothing names a document that does not exist yet.
    refute Map.has_key?(prd_context["planning"], "prd_path")
    refute Map.has_key?(prd_context["planning"], "trd_path")

    # The mandate is gone. Not renamed, not relocated — gone.
    refute Map.has_key?(prd_env, "FOREMAN_PRD_PATH")
    refute Map.has_key?(prd_env, "FOREMAN_TRD_PATH")

    # The subject IS delivered: discovery may only accept whatever the agent
    # produced if Foreman provably told the agent what to produce.
    assert prd_env["FOREMAN_TASK_TITLE"] == "Plan #{task_id}"
    assert prd_env["FOREMAN_TASK_DESCRIPTION"] == "Plan task description for #{task_id}"

    # Nothing has been captured yet, so there is no source PRD to consume.
    refute Map.has_key?(prd_env, "FOREMAN_SOURCE_PRD_PATH")

    assert File.regular?(Path.join(prd_worktree, invented_prd))

    # COMMITTED, not merely written: the working tree the old gate scanned
    # is clean here, which is exactly what run-9ff0f0ffc7e5845265d0cdcf8eb0ac2d
    # looked like when it failed `:planning_document_absent`.
    assert {"", 0} =
             System.cmd("git", ["-C", prd_worktree, "status", "--porcelain"],
               stderr_to_stdout: true
             )

    # ---- phase 2: create-trd -------------------------------------------
    assert_receive {:adapter_execute, _trd_prompt, trd_context}, @poll_timeout_ms
    assert_receive {:adapter_env, trd_env}, @poll_timeout_ms

    # The captured path — the invented one — is what the next phase reads as
    # `planning.prd_path`.
    assert trd_context["planning"]["prd_path"] == invented_prd

    trd_worktree = trd_env["FOREMAN_WORKTREE_PATH"]
    assert trd_env["FOREMAN_SOURCE_PRD_PATH"] == Path.join(trd_worktree, invented_prd)
    refute Map.has_key?(trd_env, "FOREMAN_PRD_PATH")

    # Pairing follows the document that exists, not the run. The run-derived
    # id never reaches the TRD phase.
    assert trd_context["planning"]["correlation_id"] == "c57dc188"
    refute trd_context["planning"]["correlation_id"] == binary_part(run_id, 4, 8)

    for index <- [1, 2] do
      phase_id = Identity.phase_id(run_id, index)

      {:ok, phase} =
        poll_until(
          fn ->
            case ProjectionStore.phase_projection(phase_id) do
              %{status: "completed"} = phase -> {:ok, phase}
              other -> {:error, other}
            end
          end,
          "phase #{index} completed"
        )

      assert phase.status == "completed"
    end

    assert_receive {:runner_cmd, :close}, @poll_timeout_ms
  end

  test "plan gate captures a document the agent left uncommitted" do
    # The other half of the union: an agent that writes its document and
    # commits nothing. The gate has to accept that too, so neither habit
    # decides whether the phase passes.
    %{run_id: run_id, phase_id: phase_id} =
      run_plan_capture_phase!(
        write_paths: ["docs/PRD/PRD-2026-96266fc0-left-in-the-working-tree.md"]
      )

    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.phase_projection(phase_id) do
                   %{status: "completed"} = phase -> {:ok, phase}
                   other -> {:error, other}
                 end
               end,
               "phase completed"
             )

    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "completed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run completed"
             )

    # Same wait as `await_run_failure!/1`: the provider call the terminal
    # dispatch triggers must land before on_exit kills the dispatcher.
    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms
  end

  test "project config.env reaches the worker env and its secrets are delivered for redaction" do
    # Asserted at the worker boundary: the opts the Overwatch adapter was
    # launched with are fed to the real `JidoHarnessWorker.init/1`, whose
    # `put_env` decides the env the agent process gets.
    %{run_id: run_id} =
      run_plan_capture_phase!(
        write_paths: ["docs/PRD/PRD-2026-11111111-project-env.md"],
        project_config: %{
          env: %{
            "FOO" => "bar",
            "API_TOKEN" => "s3cr3t-value"
          }
        }
      )

    assert_receive {:adapter_launch_opts, launch_opts}, @poll_timeout_ms

    assert {:ok, worker_state} =
             ForemanServer.Overwatch.Adapters.JidoHarnessWorker.init(launch_opts)

    delivered = Keyword.fetch!(worker_state.driver_opts, :env)

    assert delivered["FOO"] == "bar"
    assert delivered["FOREMAN_RUN_ID"] == run_id
    assert is_binary(delivered["FOREMAN_ARTIFACT_PATH"])
    assert delivered["API_TOKEN"] == "s3cr3t-value"

    # The redaction list is built from the same snapshot as the delivered env.
    assert worker_state.secrets == ["s3cr3t-value"]

    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "completed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run completed"
             )

    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms
  end

  test "a project config.env key in the FOREMAN_ namespace fails the phase before any worker launches" do
    # `FOREMAN_BASE_BRANCH` is the sharp case: this repo has no resolvable
    # base branch, so Foreman emits no such key and a project-supplied one
    # would reach the agent as an unverified base branch. Loud failure, not a drop.
    %{run_id: run_id, phase_id: phase_id} =
      run_plan_capture_phase!(
        write_paths: ["docs/PRD/PRD-2026-33333333-reserved-env.md"],
        expect_launch?: false,
        project_config: %{
          env: %{"FOO" => "bar", "FOREMAN_BASE_BRANCH" => "evil", "FOREMAN_RUN_ID" => "evil"}
        }
      )

    failure_reason = await_phase_failure!(phase_id)

    assert failure_reason =~ "reserved_project_env_keys"
    assert failure_reason =~ "FOREMAN_BASE_BRANCH"
    assert failure_reason =~ "FOREMAN_RUN_ID"
    refute failure_reason =~ "FOO"
    refute_received {:adapter_execute, _, _}

    await_run_failure!(run_id)
  end

  test "environment record vars and secret-store values reach the worker; secrets are redacted" do
    dir = Path.join(System.tmp_dir!(), unique_id("secrets"))
    previous = Application.get_env(:foreman_server, :secret_store)
    Application.put_env(:foreman_server, :secret_store, Keyword.put(previous, :dir, dir))

    on_exit(fn ->
      Application.put_env(:foreman_server, :secret_store, previous)
      File.rm_rf!(dir)
    end)

    %{run_id: run_id} =
      run_plan_capture_phase!(
        write_paths: ["docs/PRD/PRD-2026-55555555-env-record.md"],
        environment: %{
          vars: %{"NPM_REGISTRY" => "https://registry.example"}
        },
        secrets: %{"DEPLOY_PASSPHRASE" => "hunter2-value-zz"}
      )

    assert_receive {:adapter_launch_opts, launch_opts}, @poll_timeout_ms

    assert {:ok, worker_state} =
             ForemanServer.Overwatch.Adapters.JidoHarnessWorker.init(launch_opts)

    delivered = Keyword.fetch!(worker_state.driver_opts, :env)

    assert delivered["NPM_REGISTRY"] == "https://registry.example"
    assert delivered["DEPLOY_PASSPHRASE"] == "hunter2-value-zz"
    assert delivered["FOREMAN_RUN_ID"] == run_id
    assert "hunter2-value-zz" in worker_state.secrets

    await_run_completed!(run_id)
  end

  test "a configured project secret is redacted from the persisted WorkerStdout event" do
    # The launch opts are what `prepare_agent_launch` produced; the REAL worker
    # is started from them with a fresh worker id and fed agent output that
    # contains the secret. What counts is the event in the store.
    %{run_id: run_id} =
      run_plan_capture_phase!(
        write_paths: ["docs/PRD/PRD-2026-44444444-redaction.md"],
        project_config: %{env: %{"API_TOKEN" => "s3cr3t-value"}}
      )

    assert_receive {:adapter_launch_opts, launch_opts}, @poll_timeout_ms

    worker_id = unique_id("wkr")

    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "completed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run completed"
             )

    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms

    assert {:ok, worker_state} =
             launch_opts
             |> Keyword.put(:worker_id, worker_id)
             |> ForemanServer.Overwatch.Adapters.JidoHarnessWorker.init()

    log_events = [
      %ForemanServer.Overwatch.WorkerLogEntry{
        channel: :worker_stdout,
        data: "calling api with s3cr3t-value now",
        timestamp: "2026-08-27T00:00:00Z",
        sequence: 1
      }
    ]

    assert {:stop, :normal, _} =
             ForemanServer.Overwatch.Adapters.JidoHarnessWorker.handle_info(
               {:agent_done, {:ok, "done"}, log_events, nil},
               worker_state
             )

    {:ok, events} =
      ForemanServer.EventStore.read_stream_forward(
        ForemanServer.Overwatch.Tracker.stream_id(worker_id, run_id),
        0,
        99_999
      )

    assert [stdout] = Enum.filter(events, &(&1.event_type == "WorkerStdout"))
    assert stdout.data["line"] =~ "[REDACTED]"
    refute stdout.data["line"] =~ "s3cr3t-value"
  end

  test "a task whose project id is present but not a usable id is refused before a launch is built" do
    # Upstream gates reject these ids for whole runs; this boundary must not
    # depend on that, because a launch built from `%{}` carries no env and no
    # redaction secrets.
    for bad <- ["", 123, :project] do
      state = %{task: %{project_id: bad}, run_id: "run-bad-project"}

      assert {:error, {:invalid_project_id, ^bad}} =
               RunExecutor.phase_launch(state, %{name: :implement}, 0, %{})
    end
  end

  test "a workflow phase launch never sets no_skills, so a skill reported available is loadable" do
    # TRD-021: only the coordinator profile sets `no_skills`, and it runs no
    # workflow phase. The preflight's `:available` verdict is a promise that the
    # harness will load the skill; `--no-skills` would break it.
    state = %{
      run_id: unique_id("run-no-skills"),
      plan_context: %{},
      task: %{task_id: "t1", project_id: nil},
      completed: [],
      phase_specs: [],
      artifact_base: System.tmp_dir!(),
      project_settings: nil
    }

    for phase_spec <- [
          %{name: :implement, command: "/skill:fix-issue --foreman"},
          %{name: :implement, prompt: "do it"},
          %{name: :implement, command: "/skill:fix-issue", provider: :pi}
        ] do
      assert {:ok, launch} =
               RunExecutor.__prepare_agent_launch_for_test__(state, phase_spec, 0, 1, nil)

      refute Keyword.has_key?(launch.driver_opts.(60_000), :no_skills)
      refute Keyword.has_key?(launch.launch_opts, :no_skills)
      refute Map.has_key?(launch.phase, :no_skills)
    end
  end

  test "a project env value that cannot be stringified is a typed error, not a raise" do
    previous = Application.get_env(:foreman_server, :worker_environment)
    project_id = unique_id("legacy-env-project")

    Application.put_env(:foreman_server, :worker_environment, %{
      projects: %{project_id => %{env: %{"BAD" => %{"nested" => 1}}}}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:foreman_server, :worker_environment, previous),
        else: Application.delete_env(:foreman_server, :worker_environment)
    end)

    state = %{task: %{project_id: project_id}, run_id: "run-legacy-env"}

    assert {:error, {:invalid_project_env, ^project_id}} =
             RunExecutor.phase_launch(state, %{name: :implement}, 0, %{})
  end

  test "a project with no config.env gets only the FOREMAN_* env, the pi child marker and the unset credential names" do
    %{run_id: run_id} =
      run_plan_capture_phase!(write_paths: ["docs/PRD/PRD-2026-22222222-no-project-env.md"])

    assert_receive {:adapter_launch_opts, launch_opts}, @poll_timeout_ms

    assert {:ok, worker_state} =
             ForemanServer.Overwatch.Adapters.JidoHarnessWorker.init(launch_opts)

    delivered = Keyword.fetch!(worker_state.driver_opts, :env)

    assert delivered["FOREMAN_RUN_ID"] == run_id
    # Foreman marks its pi workers as child sessions so machine-wide pi
    # extensions do not override the phase model. The marker is Foreman's own key,
    # not project environment, so the namespace check allows it explicitly.
    assert delivered["PI_SUBAGENT_CHILD"] == "1"

    # The inherited server credentials are unset (`false`) in every agent launch, so their names
    # are present with a `false` value; nothing else outside the FOREMAN_* namespace is delivered.
    scrubbed = ForemanServer.WorkerEnvironment.inherited_secret_names()

    assert Enum.all?(Map.keys(delivered), fn key ->
             String.starts_with?(key, "FOREMAN_") or key == "PI_SUBAGENT_CHILD" or key in scrubbed
           end)

    for name <- scrubbed, do: assert(delivered[name] == false)

    assert worker_state.secrets == []

    assert {:ok, _} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "completed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run completed"
             )

    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms
  end

  test "plan gate fails loudly when the agent produced no document" do
    # Zero candidates is its own cause with its own error (AGENTS.md 5.3):
    # "the agent wrote nothing" must never read like "the agent wrote
    # something Foreman could not name".
    %{run_id: run_id, phase_id: phase_id} = run_plan_capture_phase!(write_paths: [])

    failure_reason = await_phase_failure!(phase_id)

    assert failure_reason =~ "planning_document_absent"
    assert failure_reason =~ "docs/PRD"
    refute failure_reason =~ "planning_document_ambiguous"

    await_run_failure!(run_id)
  end

  test "plan gate fails loudly and names the candidates when the agent produced several" do
    # More than one new document means Foreman cannot know which one is the
    # deliverable. Picking one (newest mtime, first alphabetically) would be
    # a coin flip reported as success, so the gate refuses and names them.
    first = "docs/PRD/PRD-2026-aaaaaaaa-first-draft.md"
    second = "docs/PRD/PRD-2026-bbbbbbbb-second-draft.md"

    %{run_id: run_id, phase_id: phase_id} = run_plan_capture_phase!(write_paths: [first, second])

    failure_reason = await_phase_failure!(phase_id)

    assert failure_reason =~ "planning_document_ambiguous"
    assert failure_reason =~ first
    assert failure_reason =~ second

    await_run_failure!(run_id)
  end

  test "a discovery-gated phase never dispatches an agent that was not told the subject" do
    # The failure discovery would otherwise hide: three live runs produced a
    # PRD on the same unrelated topic from three different task
    # descriptions. Capturing whatever the agent wrote turns that into a
    # GREEN run holding an irrelevant document. A phase whose output is
    # discovered rather than named must therefore carry the subject, or it
    # does not launch at all.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    # Neither plan context nor the task projection carries a title in this
    # test (blanked below), so no task subject reaches the env — yet this
    # manifest gates on a discovered document.
    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "feature",
      workflow_digest: "test-digest",
      worktree: %{enabled: false},
      phases: [
        %{
          name: :create_prd,
          action: :command,
          command: "/skill:ensemble-full-create-prd --foreman",
          required_file: "planning.prd_path",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-create_prd.md"])
          },
          context: %{"script_key" => script_key}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}}, _cfg, _opts ->
      send(test_pid, {:runner_cmd, :claim})
      claim_payload_json(task_id)
    end)

    expect(BrRunnerMock, :cmd, 1, fn request, _cfg, _opts ->
      send(test_pid, {:runner_cmd, :terminal, request})
      claim_payload_json(task_id)
    end)

    task =
      ProjectionStore.task_projection(task_id) |> Map.merge(%{title: "", description: ""})

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :transient,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    failure_reason = await_phase_failure!(Identity.phase_id(run_id, 1))

    assert failure_reason =~ "plan_subject_missing"
    assert failure_reason =~ "planning.prd_path"

    # The worker was never launched: no agent ran, so there was nothing to
    # discover in the first place.
    refute_received {:adapter_execute, _, _}

    await_run_failure!(run_id)
  end

  test "command: phase forwarded for feature task when requiredFile resolves through flat implementation context" do
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))
    trd_path = Path.join(System.tmp_dir!(), unique_id("trd") <> ".md")
    File.write!(trd_path, "# stub TRD for gate test")

    on_exit(fn -> File.rm_rf(trd_path) end)

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      implementation: %{
        project_root: System.tmp_dir!(),
        source_revision: "test-#{task_id}",
        implementation_key: "test-key-#{task_id}",
        trd_path: trd_path,
        beads_database_path: database_path
      },
      # Non-worktree test: project path is a plain System.tmp_dir!() directory,
      # not a git repo. Opt out of the default-on worktree. WORKFLOW-level,
      # because a run has one worktree (see run_executor.ex
      # maybe_create_worktree/2).
      worktree: %{enabled: false},
      phases: [
        %{
          name: :implement_trd_beads,
          action: :command,
          command: "/skill:ensemble-full-implement-trd-beads --foreman \"#{trd_path}\"",
          required_file: "trd_path",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-implement.md"])
          },
          context: %{"script_key" => script_key}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}},
                                     runner_project_config,
                                     [timeout_ms: 30_000] ->
      send(test_pid, {:runner_cmd, :claim})

      assert (Map.get(runner_project_config, :database_path) ||
                Map.get(runner_project_config, "database_path")) == database_path

      {:ok,
       %{
         stdout:
           Jason.encode!([
             %{
               "id" => task_id,
               "title" => "Feature #{task_id}",
               "status" => "in_progress",
               "priority" => 2,
               "dependencies" => [],
               "assignee" => "foreman-runner",
               "description" => "Feature task description",
               "notes" => nil,
               "design" => nil,
               "labels" => ["workflow", "in_progress"],
               "metadata" => %{"provider_id" => "beads", "source" => "br update"}
             }
           ]),
         stderr: "",
         exit_code: 0
       }}
    end)

    expect(BrRunnerMock, :cmd, 1, fn {:close, %{id: ^task_id}},
                                     runner_project_config,
                                     [timeout_ms: 30_000] ->
      send(test_pid, {:runner_cmd, :close})

      assert (Map.get(runner_project_config, :database_path) ||
                Map.get(runner_project_config, "database_path")) == database_path

      {:ok,
       %{
         stdout:
           Jason.encode!([
             %{
               "id" => task_id,
               "title" => "Feature #{task_id}",
               "status" => "closed",
               "priority" => 1,
               "dependencies" => [],
               "assignee" => nil,
               "description" => nil,
               "notes" => nil,
               "design" => nil,
               "labels" => [],
               "metadata" => %{}
             }
           ]),
         stderr: "",
         exit_code: 0
       }}
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :transient,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    assert_receive {:adapter_execute, prompt, context}, @poll_timeout_ms
    assert is_binary(prompt)
    assert String.starts_with?(prompt, "/skill:ensemble-full-implement-trd-beads")

    assert context["trd_path"] == trd_path

    # Non-plan run: no planning context, so the exported title now falls
    # back to the task projection's own title (AGENTS.md 5.3 / 1.5).
    assert_receive {:adapter_env, env}, @poll_timeout_ms
    assert env["FOREMAN_TASK_TITLE"] == "Feature #{task_id}"
    assert env["FOREMAN_TASK_DESCRIPTION"] == "Feature task description for #{task_id}"
    refute Map.has_key?(env, "FOREMAN_SOURCE_PRD_PATH")

    phase_id = Identity.phase_id(run_id, 1)

    {:ok, completed_phase} =
      poll_until(
        fn ->
          case ProjectionStore.phase_projection(phase_id) do
            %{status: "completed"} = phase -> {:ok, phase}
            other -> {:error, other}
          end
        end,
        "phase completed"
      )

    assert completed_phase.status == "completed"

    # Phase completion (observed above via ProjectionStore, updated
    # asynchronously off the Postgres NOTIFY -> event-subscription path) is
    # NOT causally ordered with RunExecutor's own finalize_run/maybe_complete_task
    # continuation, which is what actually dispatches the task-close command.
    # Without this wait, verify_on_exit! can race ahead of that dispatch
    # under load and report the close expectation as never invoked (see the
    # identical wait + comment on the sibling tests above).
    assert_receive {:runner_cmd, :close}, @poll_timeout_ms
  end

  test "requiredFile gate resolves the relative file from the active worktree, not the daemon cwd" do
    # The dispatch-daemon trap this guards: a relative `requiredFile: trd_path`
    # resolves `File.regular?("docs/TRD/...")` against the daemon cwd
    # (`packages/foreman_server`), where it never exists, so the gate fails
    # even though the file is material inside the worktree the agent just
    # provisioned. The executor MUST thread the active `worktree_record`
    # through to `enforce_required_file` so the path resolution joins
    # against the worktree root. This test creates a real git repo + real
    # worktree, writes the required file only inside the worktree, and
    # asserts the gate passes.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    # Sanity-check the trap control: the relative path must NOT exist
    # in the daemon cwd before the worktree exists, otherwise the test
    # would pass even without the fix.
    assert File.regular?("TRD-GATE.md") == false

    # Real git repo with one commit — `git worktree add` requires a
    # non-empty history at HEAD to create a fresh branch.
    repo_dir = Path.join(System.tmp_dir!(), "foreman-gate-#{System.unique_integer([:positive])}")
    File.rm_rf!(repo_dir)
    File.mkdir_p!(repo_dir)
    run_git!(["-C", repo_dir, "init", "--initial-branch=main"])
    run_git!(["-C", repo_dir, "config", "user.email", "gate@test"])
    run_git!(["-C", repo_dir, "config", "user.name", "Gate Test"])
    File.write!(Path.join(repo_dir, "README.md"), "seed")
    run_git!(["-C", repo_dir, "add", "."])
    run_git!(["-C", repo_dir, "commit", "--no-gpg-sign", "-m", "seed"])
    head_sha = run_git!(["-C", repo_dir, "rev-parse", "HEAD"]) |> String.trim()

    on_exit(fn ->
      File.rm_rf(repo_dir)
      # The executor's `after` block cleans up its own worktree under
      # `~/.foreman/worktrees/<project_id>/<task_id>/<run_id>/`; the `on_exit`
      # here wipes the working dir on the daemon cwd side only.
    end)

    relative_trd = "TRD-GATE.md"

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      implementation: %{
        project_root: repo_dir,
        source_revision: head_sha,
        implementation_key: String.duplicate("a", 64),
        trd_path: relative_trd,
        beads_database_path: database_path
      },
      worktree: %{
        enabled: true,
        path: "implement-trd-beads",
        cleanup: "always"
      },
      phases: [
        %{
          name: :implement_trd_beads,
          action: :command,
          command: "/skill:ensemble-full-implement-trd-beads --foreman",
          required_file: "trd_path",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-implement.md"])
          },
          context: %{"script_key" => script_key, "write_paths" => [relative_trd]}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :claim})
      assert opts == [timeout_ms: 30_000]
      claim_payload_json(task_id)
    end)

    expect(BrRunnerMock, :cmd, 1, fn {:close, %{id: ^task_id}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :close})
      assert opts == [timeout_ms: 30_000]
      close_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    # Adapter received the context. `working_directory` is the worktree path.
    assert_receive {:adapter_execute, _prompt, context}, @poll_timeout_ms
    working_directory = context["working_directory"]
    assert is_binary(working_directory) and working_directory != ""

    assert String.contains?(working_directory, run_id),
           "expected working_directory to be inside the worktree tree, got: #{working_directory}"

    # The TestAdapter materializes the relative path on disk inside the
    # worktree BEFORE returning, which is what a real agent would do.
    assert File.regular?(Path.join(working_directory, relative_trd))

    # Non-plan run, this time with an active worktree: no planning context,
    # but the exported title now falls back to the task projection's own
    # title (AGENTS.md 5.3 / 1.5).
    assert_receive {:adapter_env, env}, @poll_timeout_ms
    assert env["FOREMAN_WORKTREE_PATH"] == working_directory
    assert env["FOREMAN_TASK_TITLE"] == "Feature #{task_id}"
    refute Map.has_key?(env, "FOREMAN_SOURCE_PRD_PATH")

    phase_id = Identity.phase_id(run_id, 1)

    {:ok, completed_phase} =
      poll_until(
        fn ->
          case ProjectionStore.phase_projection(phase_id) do
            %{status: "completed"} = phase -> {:ok, phase}
            other -> {:error, other}
          end
        end,
        "phase completed"
      )

    assert completed_phase.status == "completed"

    failure_reason =
      (Map.get(completed_phase, :failure_reason) || Map.get(completed_phase, "failure_reason"))
      |> to_string()

    # Belt-and-suspenders: the regression's distinctive failure shape
    # must NOT appear in the projection.
    refute failure_reason =~ "required_file_missing"
    refute failure_reason =~ "required_file_unknown_key"

    # Wait for the close dispatch before exit so Mox sees the close expect fire.
    assert_receive {:runner_cmd, :close}, @poll_timeout_ms
  end

  test "a run resumed at phase N lowers and runs only the remaining phases" do
    # `resume_from` only chooses where the lowered program starts: phases before
    # it are not lowered, so they are not started, dispatched or committed
    # again, and the worktree step moves to the first phase that does run. The
    # task is not re-claimed (`resuming?`), so the only provider call is the
    # close at finalize.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    repo_dir =
      Path.join(System.tmp_dir!(), "foreman-resume-#{System.unique_integer([:positive])}")

    File.rm_rf!(repo_dir)
    File.mkdir_p!(repo_dir)
    run_git!(["-C", repo_dir, "init", "--initial-branch=main"])
    run_git!(["-C", repo_dir, "config", "user.email", "resume@test"])
    run_git!(["-C", repo_dir, "config", "user.name", "Resume Test"])
    File.write!(Path.join(repo_dir, "README.md"), "seed")
    run_git!(["-C", repo_dir, "add", "."])
    run_git!(["-C", repo_dir, "commit", "--no-gpg-sign", "-m", "seed"])
    head_sha = run_git!(["-C", repo_dir, "rev-parse", "HEAD"]) |> String.trim()
    on_exit(fn -> File.rm_rf(repo_dir) end)

    # The project is registered at the tmp dir, so pi's project skill directory
    # for it is `<tmp>/.pi/skills`. The name is built at run time so the suite's
    # skill seeding (which scans test sources for `/skill:<name>`) does not also
    # put it in the default home, where it would be `:available`.
    resume_skill = "resume-project-only-#{System.unique_integer([:positive])}"
    resume_skill_dir = Path.join([System.tmp_dir!(), ".pi", "skills", resume_skill])
    File.mkdir_p!(resume_skill_dir)

    File.write!(
      Path.join(resume_skill_dir, "SKILL.md"),
      "---\nname: #{resume_skill}\ndescription: test skill\n---\n"
    )

    on_exit(fn -> File.rm_rf(resume_skill_dir) end)

    phase = fn index, command ->
      %{
        name: String.to_atom("resume_phase_#{index}"),
        action: :command,
        command: command,
        index: index,
        phase_id: Identity.phase_id(run_id, index),
        artifact_template: %{path: Path.join([artifact_dir, "{run_id}-{task_id}-#{index}.md"])},
        context: %{"script_key" => "#{script_key}-#{index}"}
      }
    end

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      implementation: %{
        project_root: repo_dir,
        source_revision: head_sha,
        implementation_key: String.duplicate("b", 64),
        trd_path: "TRD-RESUME.md",
        beads_database_path: database_path
      },
      worktree: %{enabled: true, path: "implement-trd-beads", cleanup: "always"},
      phases: [
        phase.(1, "/skill:resume-phase-one --foreman"),
        phase.(2, "/skill:#{resume_skill} --foreman")
      ]
    }

    LifecycleStore.put("#{script_key}-1", %{test_pid: test_pid})
    LifecycleStore.put("#{script_key}-2", %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    expect(BrRunnerMock, :cmd, 1, fn {:close, %{id: ^task_id}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :close})
      assert opts == [timeout_ms: 30_000]
      close_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task, [resume_from: 1]]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    assert_receive {:adapter_execute, prompt, context}, @poll_timeout_ms
    assert prompt =~ resume_skill
    assert context["script_key"] == "#{script_key}-2"

    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.phase_projection(Identity.phase_id(run_id, 2)) do
                   %{status: "completed"} = completed -> {:ok, completed}
                   other -> {:error, other}
                 end
               end,
               "resumed phase 2 completed"
             )

    # The skill preflight runs again at the resumed kickoff for the phases still
    # to run, so the phase it launches carries the verdict: the skill is only in
    # the project's own skill directory (project-scoped), which pi trusts at run
    # time, so it is unverifiable.
    assert %{execution_profile: %{skill: %{state: "unverifiable"}}} =
             ProjectionStore.phase_projection(Identity.phase_id(run_id, 2))

    # Phase 1 belongs to the attempt before the resume: this run never started it.
    assert ProjectionStore.phase_projection(Identity.phase_id(run_id, 1)) == nil
    refute_received {:adapter_execute, _prompt, %{"script_key" => _}}

    assert_receive {:runner_cmd, :close}, @poll_timeout_ms
  end

  # TRD-2026-72f477ca TRD-004 / foreman-9yaz. ensemble-beads-build is a prompt: it
  # has no exit code, so its agent's turn ending normally says nothing about
  # whether the epic was built. After the last phase the run reads the Beads graph
  # (Workflow.BeadsTreeCompletion) and is only as complete as the epic's tree. The
  # graph is the verbatim `br show` fixtures test/fixtures/br/show_tree_*.json (an
  # epic, two stories, three tasks); the snapshot carries the fixture epic's id as
  # the frozen `bead_id`, as ImplementationContext freezes it at approval.
  describe "an implement-trd-beads epic tree decides the run's outcome" do
    test "AC-008-1: the agent finishing with unfinished child beads fails the phase, run and task, naming them" do
      tree = epic_tree("incomplete")
      assert tree.unfinished != [] and tree.closed != []

      %{run_id: run_id, task_id: task_id, phase_id: phase_id, artifact_path: artifact_path} =
        start_epic_run!(tree)

      assert_receive {:adapter_execute, prompt, _context}, @poll_timeout_ms
      assert prompt == "/skill:ensemble-beads-build #{tree.root} --foreman"

      # The agent's turn ended cleanly, yet the phase fails, naming exactly the
      # beads that are not closed and none of those that are.
      reason = await_phase_failure!(phase_id)
      assert reason =~ "incomplete_children"
      for id <- tree.unfinished, do: assert(reason =~ id)
      for id <- tree.closed, do: refute(reason =~ id)

      # The run is RunFailed and the epic bead is blocked (transition comment =
      # run + artifact), never closed.
      request = await_epic_run_terminal!(run_id, "failed")

      assert {:update,
              %{flags: [^task_id, "--status", "blocked", "--transition-comment", comment]}} =
               request

      assert comment == "foreman-run:#{run_id}:#{artifact_path}"
      refute_received {:runner_cmd, :terminal, _another_terminal_call}
      refute_received {:unexpected_br_call, _}
      assert %{status: "failed"} = ProjectionStore.run(run_id)
      assert %{status: "failed"} = ProjectionStore.phase_projection(phase_id)

      # The full list is in the artifact the transition comment points at.
      artifact = File.read!(artifact_path)
      assert artifact =~ "## Incomplete children of #{tree.root}"
      for id <- tree.unfinished, do: assert(artifact =~ id)
    end

    test "AC-008-2: every descendant closed completes the run although the epic's own status is still open" do
      tree = epic_tree("complete")
      assert tree.root_status == "open"

      %{run_id: run_id, task_id: task_id, phase_id: phase_id} = start_epic_run!(tree)

      assert {:ok, %{status: "completed"}} =
               poll_until(
                 fn ->
                   case ProjectionStore.phase_projection(phase_id) do
                     %{status: "completed"} = phase -> {:ok, phase}
                     other -> {:error, other}
                   end
                 end,
                 "epic phase completed"
               )

      # The task provider, not the agent, closes the epic bead.
      assert {:close, %{id: ^task_id}} = await_epic_run_terminal!(run_id, "completed")
      refute_received {:unexpected_br_call, _}

      # One `br show` per level of the tree, nothing else read.
      for level <- Map.keys(tree.levels), do: assert_received({:br_show, ^level})
    end

    test "a tree br cannot read fails the run closed: the agent's clean turn is not proof" do
      tree = epic_tree("complete")

      %{run_id: run_id, task_id: task_id, phase_id: phase_id} =
        start_epic_run!(tree, show_error: true)

      assert await_phase_failure!(phase_id) =~ "beads_tree_unreadable"

      assert {:update, %{flags: [^task_id, "--status", "blocked" | _]}} =
               await_epic_run_terminal!(run_id, "failed")

      refute_received {:unexpected_br_call, _}
    end

    test "AC-005-1/AC-005-2/AC-010-2: a resumed run re-issues the same epic id and judges the graph as it is then, whoever closed the children" do
      # Foreman keeps no progress state of its own: resuming re-runs the phase
      # command, which names only the epic (beads-build skips what is closed). A
      # human closing the remaining children before the resume is
      # indistinguishable from beads-build having closed them: the resumed run
      # reads the graph at its end and completes. (Skipping completed children is
      # beads-build's own behaviour, not observable here.)
      tree = epic_tree("complete")
      %{run_id: run_id, task_id: task_id} = start_epic_run!(tree, resume_from: 0)

      assert_receive {:adapter_execute, prompt, _context}, @poll_timeout_ms
      assert prompt == "/skill:ensemble-beads-build #{tree.root} --foreman"

      assert {:close, %{id: ^task_id}} = await_epic_run_terminal!(run_id, "completed")
      for level <- Map.keys(tree.levels), do: assert_received({:br_show, ^level})

      # Resuming does not claim the task again.
      refute_received {:runner_cmd, :claim}
      refute_received {:unexpected_br_call, _}
    end
  end

  test "an operator pause landing mid-phase commits the partial work and stops the run without failing it" do
    # The pause arrives as the agent's death with `RunControl` already holding
    # the intent: the observer's `step_failed/4` must fold that into a pause
    # (commit what the agent left behind, stop clean), not a `phase.fail` — and
    # the engine must report it as an interruption, not a failure.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    on_exit(fn -> ForemanServer.RunControl.clear(run_id) end)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    repo_dir = Path.join(System.tmp_dir!(), "foreman-pause-#{System.unique_integer([:positive])}")
    File.rm_rf!(repo_dir)
    File.mkdir_p!(repo_dir)
    run_git!(["-C", repo_dir, "init", "--initial-branch=main"])
    run_git!(["-C", repo_dir, "config", "user.email", "pause@test"])
    run_git!(["-C", repo_dir, "config", "user.name", "Pause Test"])
    File.write!(Path.join(repo_dir, "README.md"), "seed")
    run_git!(["-C", repo_dir, "add", "."])
    run_git!(["-C", repo_dir, "commit", "--no-gpg-sign", "-m", "seed"])
    head_sha = run_git!(["-C", repo_dir, "rev-parse", "HEAD"]) |> String.trim()
    on_exit(fn -> File.rm_rf(repo_dir) end)

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      implementation: %{
        project_root: repo_dir,
        source_revision: head_sha,
        implementation_key: String.duplicate("c", 64),
        trd_path: "TRD-PAUSE.md",
        beads_database_path: database_path
      },
      worktree: %{enabled: true, path: "implement-trd-beads", cleanup: "never"},
      phases: [
        %{
          name: :pause_phase,
          action: :command,
          command: "/skill:pause-phase --foreman",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{path: Path.join([artifact_dir, "{run_id}-{task_id}-pause.md"])},
          context: %{"script_key" => script_key, "pause_then_fail?" => true}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", ^task_id]}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :claim})
      assert opts == [timeout_ms: 30_000]
      claim_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    ref = Process.monitor(run_pid)

    # `:normal` — an interruption stops the executor cleanly. A failure would
    # have finalized through the terminal-dispatch helper instead.
    assert_receive {:DOWN, ^ref, :process, ^run_pid, :normal}, @poll_timeout_ms

    # The run was neither failed nor completed: it is resumable.
    assert %{status: status} = ProjectionStore.phase_projection(Identity.phase_id(run_id, 1))
    refute status in ["failed", "completed"]

    run = ProjectionStore.run(run_id)
    refute run && run.status in ["failed", "completed"]

    # The agent's uncommitted work landed on the run branch in Foreman's own
    # phase commit.
    branch = "foreman/#{task_id}/#{run_id}"
    subjects = run_git!(["-C", repo_dir, "log", "--format=%s", branch])
    assert subjects =~ "Foreman run #{run_id} phase 1"

    assert run_git!(["-C", repo_dir, "ls-tree", "-r", "--name-only", branch]) =~
             "partial-work.txt"
  end

  test "initialization failure retries run.fail dispatch instead of silently stopping" do
    # The dispatch-daemon trap this guards: if the very first `run.fail`
    # dispatch inside `emit_phase_failure` returns an error, the original
    # kickoff handler used to return `{:stop, :normal, state}` from the
    # `:kickoff` path with the reason dropped on the floor. The run
    # stayed non-terminal until StuckDetector's 15-min idle threshold
    # fired, leaving the task wedged and unblocking `task.retry` only
    # much later. The fix routes every silent-stop path through a
    # bounded-retry helper that persists the executor across transient
    # dispatcher blips and exits `:normal` once the run reaches
    # terminal state.
    #
    # We exercise the path via a `:bash` phase action — `validate_phase_action/2`
    # rejects it with `{:error, {:unsupported_phase_action, :bash}}` —
    # and inject a one-shot failure on the FIRST `run.fail` dispatch
    # via the test seam, so the second attempt inside the retry helper
    # succeeds.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    # Inject a one-shot failure: the first `run.fail` dispatch returns
    # `{:error, :test_injected_dispatch_failure}` (drives the retry
    # path); every subsequent call passes through to the real
    # `dispatch_system_command`.
    Application.put_env(
      :foreman_server,
      :run_executor_test_dispatch_attempt_count,
      0
    )

    Application.put_env(
      :foreman_server,
      :run_executor_test_dispatch_failure,
      fn attempt_count ->
        send(test_pid, {:dispatch_injection_attempt, attempt_count})

        case attempt_count do
          1 -> {:error, :test_injected_dispatch_failure}
          _ -> :passthrough
        end
      end
    )

    on_exit(fn ->
      Application.delete_env(:foreman_server, :run_executor_test_dispatch_failure)
      Application.delete_env(:foreman_server, :run_executor_test_dispatch_attempt_count)
    end)

    # `:bash` is an unsupported phase action — `validate_phase_action`
    # rejects it deterministically without needing a real worktree or
    # adapter invocation.
    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      phases: [
        %{
          name: :will_never_run,
          action: :bash,
          command: "echo hello",
          required_file: nil,
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-never.md"])
          },
          context: %{"script_key" => script_key}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    # Only the claim Mox expect is needed: `maybe_fail_task` is NEVER
    # reached because the injected first failure short-circuits
    # `emit_phase_failure`'s `with` chain before the task-level
    # dispatch.
    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :claim})
      assert opts == [timeout_ms: 30_000]
      claim_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    # `restart: :temporary` so a `:normal` exit (the desired outcome)
    # does not loop, and any other abnormal exit is observable.
    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    # The injection fires at least twice: once inside `emit_phase_failure`
    # (call 1, returns error) and once inside `finalize_terminal_dispatch`
    # (call 2, returns `:passthrough`). Subsequent dispatches would be
    # `:run_terminal` errors from the aggregate and not invoke the
    # injection because they short-circuit at `dispatch_run_fail`
    # returning `:ok` (or `:run_terminal`).
    assert_receive {:dispatch_injection_attempt, 1}, @poll_timeout_ms
    assert_receive {:dispatch_injection_attempt, 2}, @poll_timeout_ms

    # Run reached terminal `failed` via the second successful `run.fail`.
    {:ok, failed_run} =
      poll_until(
        fn ->
          case ProjectionStore.run(run_id) do
            %{status: "failed"} = run -> {:ok, run}
            other -> {:error, other}
          end
        end,
        "run failed"
      )

    # Once the run is terminal, the executor must have exited normally.
    # With `restart: :temporary`, a `:normal` exit removes the child
    # from the supervisor cleanly. Poll for `Process.alive?/1` to
    # return false rather than `Process.monitor/1` — the latter races
    # with the supervisor's registry cleanup when the exit happens
    # during the test's `assert_receive`/`poll_until` windows.
    poll_until(
      fn ->
        if Process.alive?(run_pid), do: {:error, :still_alive}, else: {:ok, :exited}
      end,
      "executor exit"
    )

    assert failed_run.status == "failed"
  end

  test "a run.fail that is rejected with not_found stops the executor and releases the slot" do
    # `{:not_found, :run, id}` means the run aggregate does not exist
    # (`Aggregates.Run.require_exists/2`): `run.fail` can never be accepted, so
    # there is no `RunFailed` for the Dispatcher to release the run's slot from,
    # and waiting does not create the aggregate. The terminal-dispatch helper
    # used to retry that rejection forever (a 60 s slow loop with no ceiling),
    # leaving the executor alive and the slot held (foreman-j9sf8). It now
    # gives up after a few attempts: it logs an error, releases the slot itself
    # and stops. Every other rejection keeps the fast-then-slow retry (the test
    # above), and `{:run_terminal, _}` still stops at once.
    #
    # Same setup as the test above, except that EVERY `run.fail` dispatch is
    # answered `not_found`, so the injection never falls through to the real
    # aggregate.
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))

    Application.put_env(
      :foreman_server,
      :run_executor_test_dispatch_attempt_count,
      0
    )

    Application.put_env(
      :foreman_server,
      :run_executor_test_dispatch_failure,
      fn attempt_count ->
        send(test_pid, {:dispatch_injection_attempt, attempt_count})
        {:error, {:not_found, :run, run_id}}
      end
    )

    on_exit(fn ->
      Application.delete_env(:foreman_server, :run_executor_test_dispatch_failure)
      Application.delete_env(:foreman_server, :run_executor_test_dispatch_attempt_count)
    end)

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      phases: [
        %{
          name: :will_never_run,
          action: :bash,
          command: "echo hello",
          required_file: nil,
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-never.md"])
          },
          context: %{"script_key" => script_key}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    # `RunAdmission.start/2` took the run's slot. Without this the "slot
    # released" assertion below could not fail.
    assert %{running: [^run_id]} = ProjectionStore.queue_status(project_id)

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", ^task_id]}}, _cfg, opts ->
      send(test_pid, {:runner_cmd, :claim})
      assert opts == [timeout_ms: 30_000]
      claim_payload_json(task_id)
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    # One dispatch from `emit_phase_failure` plus the helper's three bounded
    # attempts; there is no fifth.
    assert_receive {:dispatch_injection_attempt, 1}, @poll_timeout_ms
    assert_receive {:dispatch_injection_attempt, 2}, @poll_timeout_ms
    assert_receive {:dispatch_injection_attempt, 3}, @poll_timeout_ms
    assert_receive {:dispatch_injection_attempt, 4}, @poll_timeout_ms
    refute_receive {:dispatch_injection_attempt, 5}, 1_500

    poll_until(
      fn -> if Process.alive?(run_pid), do: {:error, :still_alive}, else: {:ok, :exited} end,
      "executor exit"
    )

    {:ok, _} =
      poll_until(
        fn ->
          %{running: running} = ProjectionStore.queue_status(project_id)
          if run_id in running, do: {:error, running}, else: {:ok, :released}
        end,
        "run slot released"
      )
  end

  ### Setup helpers

  defp stop_schema_cache do
    case Process.whereis(@cache_name) do
      nil -> :ok
      pid -> GenServer.stop(pid)
    end
  end

  defp ensure_started(child, name) do
    if Process.whereis(name) do
      :ok
    else
      case child do
        module when is_atom(module) ->
          _ = start_supervised(module)

        other ->
          _ = start_supervised(other)
      end

      :ok
    end
  end

  defp ensure_test_adapter_registered(previous_backend_adapter) do
    case previous_backend_adapter do
      TestAdapter ->
        :ok

      module when is_atom(module) and not is_nil(module) ->
        unregister_adapter(module)
        {:ok, _} = AgentRuntime.register_adapter(TestAdapter)
        :ok

      nil ->
        {:ok, _} = AgentRuntime.register_adapter(TestAdapter)
        :ok
    end
  end

  defp restore_backend_adapter(previous_backend_adapter) do
    case previous_backend_adapter do
      TestAdapter ->
        :ok

      module when is_atom(module) and not is_nil(module) ->
        unregister_adapter(TestAdapter)
        {:ok, _} = AgentRuntime.register_adapter(module)
        :ok

      nil ->
        unregister_adapter(TestAdapter)
        :ok
    end
  end

  defp previous_backend_adapter do
    configured =
      Application.get_env(:foreman_server, :agent_runtime, [])
      |> Keyword.get(:adapters, [])
      |> Enum.find_value(fn
        adapter when is_atom(adapter) ->
          name = adapter.name()

          case AdapterCatalog.lookup(name) do
            {:ok, module} -> module
            {:error, :not_found} -> nil
          end

        _ ->
          nil
      end)

    configured ||
      case AdapterCatalog.routing_snapshot() do
        [%{adapter: module} | _] -> module
        _ -> nil
      end
  end

  defp unregister_adapter(module) do
    if Process.whereis(AdapterCatalog) do
      case AdapterCatalog.unregister(module) do
        :ok -> :ok
        {:error, :not_found} -> :ok
      end
    else
      :ok
    end
  end

  defp unique_id(prefix) do
    "#{prefix}-run-executor-#{System.system_time(:nanosecond)}-#{System.unique_integer([:positive])}"
  end

  defp unique_database_path(script_key) do
    Path.join(System.tmp_dir!(), "#{script_key}.db")
  end

  # A real repo with a commit at HEAD: the default-on worktree runs
  # `git worktree add` against the project's registered path, and the
  # discovery gate runs `git status` inside the worktree it produces.
  defp init_plan_repo!(project_id) do
    repo_dir = Path.join(System.tmp_dir!(), "foreman-plan-#{System.unique_integer([:positive])}")
    File.rm_rf!(repo_dir)
    File.mkdir_p!(repo_dir)
    run_git!(["-C", repo_dir, "init", "--initial-branch=main"])
    run_git!(["-C", repo_dir, "config", "user.email", "plan@test"])
    run_git!(["-C", repo_dir, "config", "user.name", "Plan Test"])
    File.write!(Path.join(repo_dir, "README.md"), "seed")
    run_git!(["-C", repo_dir, "add", "."])
    run_git!(["-C", repo_dir, "commit", "--no-gpg-sign", "-m", "seed"])

    on_exit(fn ->
      File.rm_rf(repo_dir)
      File.rm_rf(Path.join([System.user_home!(), ".foreman/worktrees", project_id]))
    end)

    repo_dir
  end

  # Drive one plan phase gated on `planning.prd_path` whose agent writes
  # exactly `write_paths` inside its worktree, and return the ids needed to
  # assert on the outcome. The phase's fate is entirely decided by how many
  # new documents appear under `docs/PRD`.
  defp run_plan_capture_phase!(opts) do
    write_paths = Keyword.fetch!(opts, :write_paths)
    project_config = Keyword.get(opts, :project_config, %{})
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))
    repo_dir = init_plan_repo!(project_id)

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "plan",
      workflow_digest: "test-digest",
      phases: [
        %{
          name: :create_prd,
          action: :command,
          command: "/skill:ensemble-full-create-prd --foreman",
          required_file: "planning.prd_path",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-create_prd.md"])
          },
          context: %{"script_key" => script_key, "write_paths" => write_paths}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_plan_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path,
      repo_dir,
      project_config,
      Keyword.take(opts, [:environment, :secrets])
    )

    expect(BrRunnerMock, :cmd, 1, fn {:update, %{flags: ["--claim", task_id]}}, _cfg, _opts ->
      send(test_pid, {:runner_cmd, :claim})
      claim_payload_json(task_id)
    end)

    # The terminal provider call depends on the gate's verdict: a failed
    # phase reopens the task, a passed one closes it. Each shape gets the
    # payload its adapter contract expects, so a run whose gate passed
    # reaches "completed" instead of a provider contract mismatch.
    expect(BrRunnerMock, :cmd, 1, fn request, _cfg, _opts ->
      send(test_pid, {:runner_cmd, :terminal, request})

      case request do
        {:close, _payload} -> close_payload_json(task_id)
        _other -> claim_payload_json(task_id)
      end
    end)

    task = ProjectionStore.task_projection(task_id)

    run_pid =
      start_supervised!(%{
        id: {RunExecutor, run_id},
        start: {RunExecutor, :start_link, [run_id, task]},
        restart: :temporary,
        shutdown: 5_000,
        type: :worker
      })

    assert is_pid(run_pid)

    # A phase refused before launch never reaches the adapter.
    if Keyword.get(opts, :expect_launch?, true),
      do: assert_receive({:adapter_execute, _prompt, _context}, @poll_timeout_ms)

    %{run_id: run_id, phase_id: Identity.phase_id(run_id, 1)}
  end

  defp await_run_completed!(run_id) do
    assert {:ok, %{status: "completed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "completed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run completed"
             )

    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms
  end

  defp await_phase_failure!(phase_id) do
    {:ok, failed_phase} =
      poll_until(
        fn ->
          case ProjectionStore.phase_projection(phase_id) do
            %{status: "failed"} = phase -> {:ok, phase}
            other -> {:error, other}
          end
        end,
        "phase failed"
      )

    reason = Map.get(failed_phase, :failure_reason) || Map.get(failed_phase, "failure_reason")
    assert is_binary(reason)
    reason
  end

  # Wait for the RUN (not just the phase) to reach its terminal state, then
  # for the provider reopen the terminal dispatch triggers.
  # Dispatcher.handle_run_terminated/3 and the provider call both react to
  # the run's own failure event asynchronously; without both waits the test
  # can finish first, and on_exit's DispatcherRestart.restart!/0 then kills
  # Dispatcher mid-dispatch, leaving BrRunnerMock under-invoked and failing
  # verification on a race rather than on behaviour.
  defp await_run_failure!(run_id) do
    assert {:ok, %{status: "failed"}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: "failed"} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run failed"
             )

    assert_receive {:runner_cmd, :terminal, _request}, @poll_timeout_ms
  end

  defp seed_plan_project_task_and_run!(
         project_id,
         task_id,
         run_id,
         workflow_snapshot,
         database_path,
         project_path,
         project_config \\ %{},
         environment_opts \\ []
       ) do
    dispatch_system!("project.register", "project:#{project_id}", %{
      project_id: project_id,
      name: "Plan #{project_id}",
      path: project_path,
      config: project_config,
      task_provider: %{
        "provider" => "beads",
        "config" => %{"database_path" => database_path}
      }
    })

    # The environment record and secrets are written only through their own
    # commands (E4): project.register/update reject them.
    if environment = Keyword.get(environment_opts, :environment) do
      dispatch_system!(
        "project.environment.set",
        "project:#{project_id}",
        Map.put(environment, :project_id, project_id)
      )
    end

    for {name, value} <- Keyword.get(environment_opts, :secrets, %{}) do
      {:ok, _} = ForemanServer.ProjectSecrets.set(project_id, name, value, "test")
    end

    :ok =
      TaskProviderRegistry.register_for_project(project_id, BeadsAdapter, %{
        "database_path" => database_path
      })

    approval_id = unique_id("approval")

    # Beads rejects task_type "plan" with INVALID_ISSUE_TYPE (it accepts
    # task|bug|feature|epic|chore|docs|question), so a real plan run on a
    # beads-backed project always carries a domain issue type plus
    # workflow_type: "plan". PlanContext gates on the workflow, not the type.
    dispatch_system!("task.create", "task:#{task_id}", %{
      task_id: task_id,
      project_id: project_id,
      task_type: "feature",
      workflow_type: "plan",
      external_id: task_id,
      title: "Plan #{task_id}",
      description: "Plan task description for #{task_id}"
    })

    dispatch_system!("task.approve", "task:#{task_id}", %{
      task_id: task_id,
      approval_id: approval_id,
      approved_by: "run-executor-command-test",
      approved_at: "2026-08-08T00:00:00Z",
      run_id: run_id,
      workflow_snapshot: workflow_snapshot
    })

    dispatch_system!("task.dispatch", "task:#{task_id}", %{task_id: task_id})

    assert {:ok, _} =
             RunAdmission.start(project_id, %{
               run_id: run_id,
               task_id: task_id,
               project_id: project_id,
               approval_id: approval_id,
               workflow_snapshot: workflow_snapshot,
               phase_specs: Map.get(workflow_snapshot, :phases, [])
             })
  end

  defp seed_feature_project_task_and_run!(
         project_id,
         task_id,
         run_id,
         workflow_snapshot,
         database_path
       ) do
    dispatch_system!("project.register", "project:#{project_id}", %{
      project_id: project_id,
      name: "Feature #{project_id}",
      path: System.tmp_dir!(),
      task_provider: %{
        "provider" => "beads",
        "config" => %{"database_path" => database_path}
      }
    })

    :ok =
      TaskProviderRegistry.register_for_project(project_id, BeadsAdapter, %{
        "database_path" => database_path
      })

    approval_id = unique_id("approval")

    impl_key =
      Map.get(workflow_snapshot, :implementation, %{})
      |> Map.get(:implementation_key, "feature-key-#{task_id}")

    dispatch_system!("task.create", "task:#{task_id}", %{
      task_id: task_id,
      project_id: project_id,
      task_type: "feature",
      external_id: task_id,
      title: "Feature #{task_id}",
      description: "Feature task description for #{task_id}",
      implementation_key: impl_key
    })

    dispatch_system!("task.approve", "task:#{task_id}", %{
      task_id: task_id,
      approval_id: approval_id,
      approved_by: "run-executor-command-test",
      approved_at: "2026-08-08T00:00:00Z",
      run_id: run_id,
      workflow_snapshot: workflow_snapshot
    })

    dispatch_system!("task.dispatch", "task:#{task_id}", %{task_id: task_id})

    assert {:ok, _} =
             RunAdmission.start(project_id, %{
               run_id: run_id,
               task_id: task_id,
               project_id: project_id,
               approval_id: approval_id,
               workflow_snapshot: workflow_snapshot,
               phase_specs: Map.get(workflow_snapshot, :phases, [])
             })
  end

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

  defp poll_until(fun, label) do
    deadline = System.monotonic_time(:millisecond) + @poll_timeout_ms
    do_poll(fun, deadline, label)
  end

  defp do_poll(fun, deadline, label) do
    case fun.() do
      {:ok, _} = ok ->
        ok

      {:error, _} ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timeout waiting for #{label}")
        else
          Process.sleep(25)
          do_poll(fun, deadline, label)
        end
    end
  end

  defp expect_schema_boot_fetches do
    expect(BrRunnerMock, :cmd, 4, fn {:schema, %{schema: schema_name}}, %{}, [] ->
      {:ok, %{stdout: Jason.encode!(schema_document(schema_name))}}
    end)
  end

  defp schema_document("ready-issue") do
    %{
      "type" => "object",
      "required" => [
        "id",
        "title",
        "status",
        "priority",
        "dependencies",
        "assignee",
        "description",
        "notes",
        "design",
        "labels",
        "metadata"
      ],
      "properties" => %{
        "id" => %{"type" => "string"},
        "title" => %{"type" => "string"},
        "status" => %{"type" => "string"},
        "priority" => %{"type" => "integer"},
        "dependencies" => %{"type" => "array"},
        "assignee" => %{"type" => ["string", "null"]},
        "description" => %{"type" => ["string", "null"]},
        "notes" => %{"type" => ["string", "null"]},
        "design" => %{"type" => ["string", "null"]},
        "labels" => %{"type" => "array"},
        "metadata" => %{"type" => "object"}
      }
    }
  end

  defp schema_document("issue-details") do
    %{
      "type" => "object",
      "required" => ["id", "description"],
      "properties" => %{
        "id" => %{"type" => "string"},
        "description" => %{"type" => "string"}
      }
    }
  end

  defp schema_document("error") do
    %{
      "type" => "object",
      "required" => ["code", "message"],
      "properties" => %{
        "code" => %{"type" => "string"},
        "message" => %{"type" => "string"}
      }
    }
  end

  defp schema_document("commands") do
    %{
      "type" => "object",
      "required" => ["name"],
      "properties" => %{
        "name" => %{"type" => "string"}
      }
    }
  end

  # Run a git command and return combined stdout/stderr. Raises on
  # non-zero exit so test failures surface immediately with the git
  # output that caused them.
  defp run_git!(args) do
    {output, 0} = System.cmd("git", args, stderr_to_stdout: true)
    output
  end

  defp claim_payload_json(task_id) do
    {:ok,
     %{
       stdout:
         Jason.encode!([
           %{
             "id" => task_id,
             "title" => "Feature #{task_id}",
             "status" => "in_progress",
             "priority" => 2,
             "dependencies" => [],
             "assignee" => "foreman-runner",
             "description" => "Feature task description",
             "notes" => nil,
             "design" => nil,
             "labels" => ["workflow", "in_progress"],
             "metadata" => %{"provider_id" => "beads", "source" => "br update"}
           }
         ]),
       stderr: "",
       exit_code: 0
     }}
  end

  defp close_payload_json(task_id) do
    {:ok,
     %{
       stdout:
         Jason.encode!([
           %{
             "id" => task_id,
             "title" => "Feature #{task_id}",
             "status" => "closed",
             "priority" => 1,
             "dependencies" => [],
             "assignee" => nil,
             "description" => nil,
             "notes" => nil,
             "design" => nil,
             "labels" => [],
             "metadata" => %{}
           }
         ]),
       stderr: "",
       exit_code: 0
     }}
  end

  defp blocked_payload_json(task_id) do
    {:ok,
     %{
       stdout:
         Jason.encode!([
           %{
             "id" => task_id,
             "title" => "Feature #{task_id}",
             "status" => "blocked",
             "priority" => 2,
             "dependencies" => [],
             "assignee" => nil,
             "description" => nil,
             "notes" => nil,
             "design" => nil,
             "labels" => [],
             "metadata" => %{}
           }
         ]),
       stderr: "",
       exit_code: 0
     }}
  end

  # The epic tree BrRunnerMock serves as `br show` answers: the verbatim
  # test/fixtures/br/show_tree_<state>_{epic,stories,tasks}.json. `levels` maps the
  # sorted ids one `br show` asks for to its answer.
  defp epic_tree(state) do
    [epic] = BrFixtures.decode!("show_tree_#{state}_epic.json")
    stories = BrFixtures.decode!("show_tree_#{state}_stories.json")
    tasks = BrFixtures.decode!("show_tree_#{state}_tasks.json")
    ids = fn issues -> issues |> Enum.map(& &1["id"]) |> Enum.sort() end
    descendants = stories ++ tasks

    %{
      root: epic["id"],
      root_status: epic["status"],
      levels: %{[epic["id"]] => [epic], ids.(stories) => stories, ids.(tasks) => tasks},
      unfinished: for(issue <- descendants, issue["status"] != "closed", do: issue["id"]),
      closed: for(issue <- descendants, issue["status"] == "closed", do: issue["id"])
    }
  end

  # Drives a real RunExecutor over a one-phase implement-trd-beads snapshot whose
  # frozen `bead_id` is the tree's root. Every br call goes through ONE stub (a
  # second `expect` would be consumed out of order): the claim, each `br show`
  # level (answered from `tree.levels`, or failing with `show_error: true`) and
  # the terminal call (the epic bead blocked on failure, closed on completion),
  # which is reported as {:runner_cmd, :terminal, request}; anything else is
  # reported as {:unexpected_br_call, request} and fails.
  defp start_epic_run!(tree, opts \\ []) do
    expect_schema_boot_fetches()
    start_supervised!(JsonSchemaCache)

    test_pid = self()
    project_id = unique_id("project")
    task_id = unique_id("task")

    run_id =
      "run-" <> Base.encode16(:crypto.hash(:sha256, "task-#{task_id}-approve"), case: :lower)

    script_key = unique_id("script")
    database_path = unique_database_path(script_key)
    artifact_dir = Path.join(System.tmp_dir!(), unique_id("artifacts"))
    artifact_path = Path.join(artifact_dir, "#{run_id}-#{task_id}-implement.md")
    on_exit(fn -> File.rm_rf(artifact_dir) end)

    workflow_snapshot = %{
      run_id: run_id,
      workflow_name: "implement-trd-beads",
      workflow_digest: "test-digest",
      implementation: %{
        project_root: System.tmp_dir!(),
        source_revision: "test-#{task_id}",
        implementation_key: "test-key-#{task_id}",
        trd_path: "docs/TRD/TRD-EPIC.md",
        bead_id: tree.root,
        beads_database_path: database_path
      },
      worktree: %{enabled: false},
      phases: [
        %{
          name: :implement_trd_beads,
          action: :command,
          command: "/skill:ensemble-beads-build #{tree.root} --foreman",
          index: 1,
          phase_id: Identity.phase_id(run_id, 1),
          artifact_template: %{
            path: Path.join([artifact_dir, "{run_id}-{task_id}-implement.md"])
          },
          context: %{"script_key" => script_key}
        }
      ]
    }

    LifecycleStore.put(script_key, %{test_pid: test_pid})

    seed_feature_project_task_and_run!(
      project_id,
      task_id,
      run_id,
      workflow_snapshot,
      database_path
    )

    show_error? = Keyword.get(opts, :show_error, false)

    stub(BrRunnerMock, :cmd, fn request, _cfg, _opts ->
      case request do
        {:update, %{flags: ["--claim", ^task_id]}} ->
          send(test_pid, {:runner_cmd, :claim})
          claim_payload_json(task_id)

        {:show, %{flags: flags}} ->
          level = Enum.sort(flags)
          send(test_pid, {:br_show, level})

          case Map.fetch(tree.levels, level) do
            {:ok, answer} when not show_error? ->
              {:ok, %{stdout: Jason.encode!(answer), stderr: "", exit_code: 0}}

            _unreadable ->
              {:error, %{stdout: "", stderr: "br: database is locked", exit_code: 1}}
          end

        {:update, %{flags: [^task_id, "--status", "blocked", "--transition-comment", _comment]}} ->
          send(test_pid, {:runner_cmd, :terminal, request})
          blocked_payload_json(task_id)

        {:close, %{id: ^task_id}} ->
          send(test_pid, {:runner_cmd, :terminal, request})
          close_payload_json(task_id)

        other ->
          send(test_pid, {:unexpected_br_call, other})
          {:error, %{stdout: "", stderr: "unexpected br call", exit_code: 1}}
      end
    end)

    task = ProjectionStore.task_projection(task_id)

    start_supervised!(%{
      id: {RunExecutor, run_id},
      start: {RunExecutor, :start_link, [run_id, task, Keyword.take(opts, [:resume_from])]},
      restart: :temporary,
      shutdown: 5_000,
      type: :worker
    })

    %{
      run_id: run_id,
      task_id: task_id,
      phase_id: Identity.phase_id(run_id, 1),
      artifact_path: artifact_path
    }
  end

  # Waits for the run's terminal state and for the one provider call it triggers
  # (see await_run_failure!/1), and returns that call's request.
  defp await_epic_run_terminal!(run_id, status) do
    assert {:ok, %{status: ^status}} =
             poll_until(
               fn ->
                 case ProjectionStore.run(run_id) do
                   %{status: ^status} = run -> {:ok, run}
                   other -> {:error, other}
                 end
               end,
               "run #{status}"
             )

    assert_receive {:runner_cmd, :terminal, request}, @poll_timeout_ms
    request
  end
end
