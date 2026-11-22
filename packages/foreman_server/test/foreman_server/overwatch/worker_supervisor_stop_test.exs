defmodule ForemanServer.Overwatch.WorkerSupervisorStopTest do
  @moduledoc """
  Covers `WorkerSupervisor.stop_run_workers/1` — the deterministic kill path a
  terminal run event uses so a run's agent cannot outlive the run.

  The test app does not start `ForemanServer.Overwatch` (Overwatch is disabled
  in `config/test.exs`), so each example owns a `WorkerRegistry` and a
  `WorkerSupervisor` under their canonical names via `start_supervised!/2`.
  """
  use ExUnit.Case, async: false

  alias ForemanServer.Overwatch.StopReport
  alias ForemanServer.Overwatch.WorkerSupervisor

  @registry ForemanServer.Overwatch.WorkerRegistry

  defp start_tree do
    # The Registry is a sibling child of the supervisor in the app tree
    # (ForemanServer.Overwatch), not a child of it, so start both.
    start_supervised!({Registry, keys: :unique, name: @registry}, id: :worker_registry)
    start_supervised!({WorkerSupervisor, []}, id: :worker_supervisor)
  end

  # A DynamicSupervisor child that registers itself in the WorkerRegistry under
  # the same `"#{run_id}:#{worker_id}"` key `LaunchWorker` uses. It must
  # register from inside: `Registry.register/3` records the calling process.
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

  defp unique_run_id do
    "wsst-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
  end

  describe "stop_run_workers/1" do
    test "terminates the worker registered for the run" do
      start_tree()
      run_id = unique_run_id()
      pid = start_worker(run_id, "worker-a")
      assert Process.alive?(pid)

      assert %StopReport{run_id: ^run_id, stopped: [stopped], unstopped: []} =
               WorkerSupervisor.stop_run_workers(run_id)

      assert stopped == pid
      refute Process.alive?(pid)
      assert WorkerSupervisor.list_pids_for_run(run_id) == []
    end

    test "terminates every worker of the run and leaves other runs alone" do
      start_tree()
      run_a = unique_run_id()
      run_b = unique_run_id()
      pid_a1 = start_worker(run_a, "worker-a1")
      pid_a2 = start_worker(run_a, "worker-a2")
      pid_b = start_worker(run_b, "worker-b")

      assert %{stopped: stopped, unstopped: []} = WorkerSupervisor.stop_run_workers(run_a)
      assert Enum.sort([pid_a1, pid_a2]) == Enum.sort(stopped)
      refute Process.alive?(pid_a1)
      refute Process.alive?(pid_a2)
      assert Process.alive?(pid_b)
      assert WorkerSupervisor.list_pids_for_run(run_b) == [pid_b]
    end

    test "reports a worker the supervisor cannot stop as unstopped" do
      start_tree()
      run_id = unique_run_id()
      # Registered in the WorkerRegistry but NOT a child of the supervisor, so
      # `DynamicSupervisor.terminate_child/2` returns `{:error, :not_found}`.
      # `Registry.register/3` replies with the registering process, so the pid
      # is taken from the registration itself rather than assumed to be self().
      {:ok, pid} =
        Agent.start_link(fn -> Registry.register(@registry, "#{run_id}:orphan", nil) end)

      assert Process.alive?(pid)

      assert %{stopped: [], unstopped: [unstopped]} = WorkerSupervisor.stop_run_workers(run_id)
      assert unstopped == pid
      assert Process.alive?(pid)
    end

    test "returns an empty report for a run with no registered workers" do
      start_tree()

      assert %StopReport{stopped: [], unstopped: []} =
               WorkerSupervisor.stop_run_workers(unique_run_id())
    end

    test "does not raise when the WorkerSupervisor is not running" do
      # Registry without a supervisor: the shape `list_pids_for_run/1` already
      # tolerates, and `stop_run_workers/1` promises in its @doc.
      start_supervised!({Registry, keys: :unique, name: @registry}, id: :worker_registry)
      assert is_nil(Process.whereis(WorkerSupervisor))

      {:ok, pid} =
        Agent.start_link(fn -> Registry.register(@registry, "orphan-run:worker-a", nil) end)

      assert %StopReport{run_id: "orphan-run", stopped: [], unstopped: [^pid]} =
               WorkerSupervisor.stop_run_workers("orphan-run")

      assert Process.alive?(pid)
    end
  end
end
