defmodule ForemanServer.Workflow.DispatcherBridgeTest do
  @moduledoc """
  Regression test for the approval → dispatch → run.start pipeline.

  Exercises the actual wired Dispatcher GenServer (subscribed to
  ProjectionStore in `Application.start/2`) end-to-end through the public
  CommandGateway operators. Asserts that:

    1. project.register + task.create + task.approve project the task to
       status `ready`.
    2. Within a bounded window the Dispatcher reacts to `TaskApproved`
       by issuing `task.dispatch`, which lands a `TaskDispatched`
       event and projects the task to status `in_progress`.
    3. The Dispatcher then reacts to `TaskDispatched` by issuing
       `run.start`, which creates a run projection bound to the same
       run_id derived from `(task_id, approval_id)`.
  """

  use ExUnit.Case, async: false
  @moduletag timeout: 90_000

  alias ForemanServer.{CommandGateway, ProjectionStore}
  alias ForemanServer.TestSupport.RunSlotsReset

  # 8s is comfortable in isolation, but the real Dispatcher/RunLifecycleReconciler
  # subscribe to the EventStore's global "$all" stream, which accumulates
  # events monotonically across the whole `mix test` process; late in a full
  # 2300+ test suite run there can be tens of thousands of backlogged events
  # to catch up on before this test's own dispatch reacts, causing sporadic
  # false-negative timeouts under load that don't reproduce in isolation.
  @poll_timeout_ms 30_000

  defp poll_until(fun, message) do
    deadline = System.monotonic_time(:millisecond) + @poll_timeout_ms
    do_poll(fun, deadline, message)
  end

  defp do_poll(fun, deadline, message) do
    case fun.() do
      {:ok, value} ->
        value

      other ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for #{message} (last: #{inspect(other)})")
        else
          Process.sleep(25)
          do_poll(fun, deadline, message)
        end
    end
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
    ensure_started(ForemanServer.TaskProvider.Registry, ForemanServer.TaskProvider.Registry)

    ensure_started(
      {Registry, keys: :unique, name: ForemanServer.RunExecutorRegistry},
      ForemanServer.RunExecutorRegistry
    )

    ensure_started(
      ForemanServer.AgentRuntime.AdapterCatalog,
      ForemanServer.AgentRuntime.AdapterCatalog
    )

    ensure_started(ForemanServer.Workflow.Catalog, ForemanServer.Workflow.Catalog)
    ensure_started(ForemanServer.Workflow.RunSupervisor, ForemanServer.Workflow.RunSupervisor)
    ensure_started(ForemanServer.Workflow.Dispatcher, ForemanServer.Workflow.Dispatcher)
    ensure_started(ForemanServer.CommandRouter, ForemanServer.CommandRouter)

    on_exit(fn -> terminate_run_supervisor_children() end)

    :ok
  end

  setup do
    # `run_slots:global` is a process-wide singleton shared across every
    # test file (and, in this shared-Postgres dev environment, every
    # concurrently-running mix test invocation). Without a reset, holders
    # leaked by earlier runs exhaust the default capacity (3) and this
    # test's admission silently queues instead of reserving a slot — see
    # foreman-test-isolation root causes #2/#3.
    RunSlotsReset.reset!()

    # Root cause: `ForemanServer.TestSupport.ProjectionStoreReset.reset!/1`
    # defaults to clobbering ProjectionStore's subscribers map (root cause
    # #4). Any earlier async: false test in the same `mix test` process
    # that calls the bare `reset!()` (no `keep_subscribers: true`)
    # permanently drops the Dispatcher's subscription for the rest of the
    # run — `RunSlotsReset.reset!()`'s own `keep_subscribers: true` can
    # only preserve a subscription that still exists; it cannot restore
    # one an earlier test already wiped. Force the live Dispatcher to
    # resubscribe unconditionally so this test does not depend on test
    # execution order to see a reacting Dispatcher.
    ensure_dispatcher_subscribed()
    :ok
  end

  defp ensure_dispatcher_subscribed do
    case Process.whereis(ForemanServer.Workflow.Dispatcher) do
      pid when is_pid(pid) ->
        :sys.replace_state(ForemanServer.ProjectionStore, fn state ->
          %{state | subscribers: Map.put(state.subscribers, pid, true)}
        end)

      nil ->
        flunk(
          "ForemanServer.Workflow.Dispatcher is not running; cannot ensure ProjectionStore subscription"
        )
    end
  end

  defp terminate_run_supervisor_children do
    sup = Process.whereis(ForemanServer.Workflow.RunSupervisor)

    if sup do
      ForemanServer.Workflow.RunSupervisor.which_runs()
      |> Enum.each(fn
        {_id, pid, _type, _modules} when is_pid(pid) ->
          terminate_run_supervisor_child(sup, pid)

        _ ->
          :ok
      end)
    end

    :ok
  end

  defp terminate_run_supervisor_child(sup, pid) do
    :ok = DynamicSupervisor.terminate_child(sup, pid)
  end

  defp unique_id(prefix) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    "#{prefix}-dispatcher-bridge-#{suffix}"
  end

  defp wait_for_status(task_id, target) do
    poll_until(
      fn ->
        case ProjectionStore.task_projection(task_id) do
          %{status: ^target} = task -> {:ok, task}
          %{status: other} -> {:error, {:status, other}}
          nil -> {:error, :missing}
        end
      end,
      "task #{task_id} status=#{target}"
    )
  end

  # The task enters `in_progress` at task.dispatch and leaves it when the run
  # ends. This test points the project at a non-git temp dir, so the run can
  # fail in less than one poll interval; a poll for `in_progress` alone then
  # misses the transient state. Any post-dispatch status proves the bridge ran.
  defp wait_for_dispatched(task_id) do
    poll_until(
      fn ->
        case ProjectionStore.task_projection(task_id) do
          %{status: status} = task when status in ["in_progress", "failed", "completed"] ->
            {:ok, task}

          %{status: other} ->
            {:error, {:status, other}}

          nil ->
            {:error, :missing}
        end
      end,
      "task #{task_id} dispatched"
    )
  end

  # The run in this fixture fails almost immediately (its project path is not a git
  # repo), and finishing a run releases its reservation. Polling the LIVE reservation
  # list therefore races: under load the poll can first look after the release and
  # see nothing (`{:error, []}`). The recorded `ProjectRunReserved` event is
  # permanent, so wait for that instead.
  defp wait_for_run_reservation(project_id, run_id) do
    poll_until(
      fn ->
        case ForemanServer.EventStore.read_stream_forward("project:#{project_id}", 0, 1_000) do
          {:ok, events} ->
            if Enum.any?(events, &reserved_event_for?(&1, run_id)),
              do: {:ok, run_id},
              else: {:error, Enum.map(events, & &1.event_type)}

          {:error, reason} ->
            {:error, reason}
        end
      end,
      "ProjectRunReserved event #{project_id}/#{run_id}"
    )
  end

  defp reserved_event_for?(%{event_type: "ProjectRunReserved", data: data}, run_id) do
    data = if is_struct(data), do: Map.from_struct(data), else: data
    Map.new(data, fn {key, value} -> {to_string(key), value} end)["run_id"] == run_id
  end

  defp reserved_event_for?(_event, _run_id), do: false

  defp wait_for_run(run_id) do
    poll_until(
      fn ->
        case ProjectionStore.run(run_id) do
          %{run_id: ^run_id} = run -> {:ok, run}
          %{run_id: other} -> {:error, {:run_id_mismatch, other}}
          nil -> {:error, :missing}
        end
      end,
      "run #{run_id}"
    )
  end

  defp wait_for_project(project_id) do
    poll_until(
      fn ->
        case ProjectionStore.project_projection(project_id) do
          %{project_id: ^project_id} = project -> {:ok, project}
          nil -> {:error, :missing}
        end
      end,
      "project #{project_id}"
    )
  end

  describe "approval → dispatch → run.start bridge" do
    test "TaskApproved triggers task.dispatch then run.start via the wired Dispatcher" do
      project_id = unique_id("proj")
      task_id = unique_id("task")
      approval_id = unique_id("approval")

      # task.create aggregate requires a registered project (its
      # validate_project_allows_tasks guard). Pre-create one via raw
      # command dispatch — `project.register` is an operator type.
      assert {:ok, _} =
               CommandGateway.dispatch_operator(
                 %{
                   command_id: "test-#{project_id}",
                   aggregate_id: "project:#{project_id}",
                   type: "project.register",
                   payload: %{
                     project_id: project_id,
                     name: "Dispatcher Bridge #{project_id}",
                     path: System.tmp_dir!()
                   }
                 },
                 CommandGateway.Caller.operator()
               )

      wait_for_project(project_id)

      assert {:ok, _} =
               CommandGateway.dispatch_operator(
                 %{
                   command_id: "test-#{task_id}",
                   aggregate_id: "task:#{task_id}",
                   type: "task.create",
                   payload: %{
                     task_id: task_id,
                     project_id: project_id,
                     task_type: "implement",
                     title: "bridge test"
                   }
                 },
                 CommandGateway.Caller.operator()
               )

      _ = wait_for_status(task_id, "open")

      assert {:ok, _} =
               CommandGateway.dispatch_operator(
                 %{
                   command_id: approval_id,
                   aggregate_id: "task:#{task_id}",
                   type: "task.approve",
                   payload: %{
                     task_id: task_id,
                     approved_by: "dispatcher-bridge-test"
                   }
                 },
                 CommandGateway.Caller.operator()
               )

      approved = wait_for_status(task_id, "ready")
      assert approved.approval_id
      assert approved.run_id
      assert approved.workflow_snapshot

      run_id = approved.run_id

      assert ^run_id = wait_for_run_reservation(project_id, run_id)

      dispatched = wait_for_dispatched(task_id)
      assert dispatched.run_id == run_id

      run = wait_for_run(run_id)
      assert run.task_id == task_id

      refute is_nil(run.status) or run.status == "",
             "run #{run_id} should have a status, got: #{inspect(run)}"

      # The fixture's project path is not a git repo, so the run always ends
      # `failed` for exactly that reason. Any other failure reason would mean
      # dispatch itself broke, which this test must not tolerate.
      if dispatched.status == "failed" do
        assert dispatched.failure_reason =~ "not_a_git_repo"
      end
    end
  end

  defp ensure_started(child_spec, name) do
    if Process.whereis(name) do
      :ok
    else
      start_supervised!(child_spec)
      :ok
    end
  end
end
