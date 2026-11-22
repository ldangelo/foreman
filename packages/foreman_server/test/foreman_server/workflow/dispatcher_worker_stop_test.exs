defmodule ForemanServer.Workflow.DispatcherWorkerStopTest do
  @moduledoc """
  Covers the `RunExecutor` race the Overwatch takeover removed: the old stop
  path lived in `RunExecutor`'s `terminate/2`, so a run that failed while its
  worker was still starting won the race and left the agent running (observed:
  a worker alive 8m42s after its `RunFailed`). The dispatcher is the only
  consumer of the run-lifetime event stream and is guaranteed to see the
  terminal event, so it now calls `WorkerSupervisor.stop_run_workers/1`
  directly. These tests hold that wiring — a run event that ends or pauses the
  run must kill its registered worker.
  """
  use ExUnit.Case, async: false

  alias ForemanServer.Overwatch.WorkerSupervisor
  alias ForemanServer.TestSupport.Eventually
  alias ForemanServer.Workflow.Dispatcher

  @registry ForemanServer.Overwatch.WorkerRegistry

  setup do
    # The dispatcher runs as an app child; a projection event it processes here
    # would otherwise race real work off the real event log.
    :ok = ForemanServer.DispatcherQuiesce.suspend!()

    start_supervised!({Registry, keys: :unique, name: @registry}, id: :worker_registry)
    start_supervised!({WorkerSupervisor, []}, id: :worker_supervisor)
    # An app child under `mix test`; requested explicitly so the example does
    # not depend on the app tree. `handle_run_terminated/3` calls into it.
    # RunControl is started by the application; no need to start it here

    :ok
  end

  defp start_worker(run_id, worker_id) do
    {:ok, pid} =
      DynamicSupervisor.start_child(
        WorkerSupervisor,
        Supervisor.child_spec(
          {Agent, fn -> Registry.register(@registry, "#{run_id}:#{worker_id}", nil) end},
          id: {:fake_worker, run_id, worker_id},
          restart: :temporary
        )
      )

    pid
  end

  defp send_envelope(event_type, run_id, payload \\ %{}) do
    {:noreply, _state} =
      Dispatcher.handle_info(
        {:projection_event, %{event_type: event_type, data: Map.put(payload, :run_id, run_id)}},
        %{pending: %{}}
      )
  end

  describe "agent-killing run events stop the run's workers" do
    test "RunFailed kills the worker registered for the run" do
      run_id = unique_run_id()
      pid = start_worker(run_id, "worker-a")
      assert Process.alive?(pid)

      send_envelope("RunFailed", run_id, %{status: "failed", failure_reason: "boom"})

      # The stop runs in a detached Task so the projection subscriber is not
      # blocked by it — the pid dies asynchronously.
      Eventually.await(fn -> Process.alive?(pid) == false end,
        timeout: 5_000,
        message: "worker #{inspect(pid)} still alive after RunFailed"
      )

      assert WorkerSupervisor.list_pids_for_run(run_id) == []
    end

    for event_type <- ~w(RunCancelled RunFlaggedStuck) do
      test "#{event_type} kills the worker registered for the run" do
        run_id = unique_run_id()
        pid = start_worker(run_id, "worker-a")

        send_envelope("#{unquote(event_type)}", run_id, %{status: "cancelled"})

        Eventually.await(fn -> Process.alive?(pid) == false end, timeout: 5_000)
      end
    end

    test "a worker of another run is left alone" do
      mine = unique_run_id()
      other = unique_run_id()
      my_pid = start_worker(mine, "worker-a")
      other_pid = start_worker(other, "worker-a")

      send_envelope("RunFailed", mine, %{status: "failed", failure_reason: "boom"})

      Eventually.await(fn -> Process.alive?(my_pid) == false end, timeout: 5_000)
      assert Process.alive?(other_pid)
      assert WorkerSupervisor.list_pids_for_run(other) == [other_pid]
    end

    test "RunCompleted does not stop workers" do
      run_id = unique_run_id()
      pid = start_worker(run_id, "worker-a")

      send_envelope("RunCompleted", run_id, %{status: "completed"})

      # `RunCompleted` is not an agent-killing event: the run's worker is torn
      # down by its own completion path, not by this hook.
      Process.sleep(200)
      assert Process.alive?(pid)
      assert WorkerSupervisor.list_pids_for_run(run_id) == [pid]
    end
  end

  describe "RunPaused stops the run's workers" do
    setup do
      # `handle_run_stopped/3` only acts when the run projection says
      # "paused". `DispatchRun` normally gets there via `run.paused`, which
      # needs the full command pipeline, so the read model is stubbed — the
      # same shape `dispatcher_slot_release_test.exs` stubs.
      {:ok, _} = Application.ensure_all_started(:meck)
      :meck.new(ForemanServer.ProjectionStore, [:passthrough, :no_link])

      on_exit(fn ->
        if :meck.validate(ForemanServer.ProjectionStore) do
          :meck.unload(ForemanServer.ProjectionStore)
        end
      end)

      :meck.expect(ForemanServer.ProjectionStore, :run, fn run_id ->
        %{run_id: run_id, status: "paused", project_id: nil}
      end)

      :ok
    end

    test "RunPaused kills the worker registered for the run" do
      run_id = unique_run_id()
      pid = start_worker(run_id, "worker-a")

      send_envelope("RunPaused", run_id)

      Eventually.await(fn -> Process.alive?(pid) == false end,
        timeout: 5_000,
        message: "worker #{inspect(pid)} still alive after RunPaused"
      )
    end
  end

  defp unique_run_id do
    "dispatcher-stop-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
  end
end
