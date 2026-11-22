# PLAN — stop a run's Overwatch workers on terminal/paused states

## 1. Verdict

**Real bug** on this tree (`main` @ 6905638c):

- `grep -rn "stop_run_workers" packages/` → no hits. `worker_supervisor.ex` has
  only `stop_worker/2` (:107) and `list_pids_for_run/1` (:149).
- `workflow/dispatcher.ex` `handle_run_terminated/3` (641-667) calls only
  `RunControl.request/2` + `RunControl.cancel_agent/1`; `handle_run_stopped/3`
  (675-698) the same. Neither touches `WorkerSupervisor`.
- `RunControl.cancel_agent/1` is unreliable: `RunExecutor.terminate/2`
  (`run_executor.ex:401`) calls `RunControl.clear(state.run_id)`, so when the
  terminal projection event reaches the Dispatcher the ETS entry is usually gone
  and `cancel_agent/1` returns `{:error, :no_agent}` while the LaunchWorker lives.

## 2. Root cause

No stop path from the Dispatcher to Overwatch on terminal/pause. Fix: add a
typed `stop_run_workers/1` on `WorkerSupervisor`, call it from both handlers.

## 3. Failing check first

Write the test files of edits 4 and 5 **before** the lib edits, then:

```
devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix test test/foreman_server/overwatch/worker_supervisor_stop_test.exs test/foreman_server/workflow/dispatcher_worker_stop_test.exs'
```

Red: compile error `undefined function
ForemanServer.Overwatch.WorkerSupervisor.stop_run_workers/1`.

## 4. Edits (in order)

### Edit 1 — new `packages/foreman_server/lib/foreman_server/overwatch/stop_report.ex`

```elixir
defmodule ForemanServer.Overwatch.StopReport do
  @moduledoc """
  Outcome of `ForemanServer.Overwatch.WorkerSupervisor.stop_run_workers/1`:
  which LaunchWorker pids of a run were terminated and which survived. A
  non-empty `unstopped` is a defect to log, never to ignore.
  """

  @enforce_keys [:run_id, :stopped, :unstopped]
  defstruct [:run_id, :stopped, :unstopped]

  @type t :: %__MODULE__{run_id: String.t(), stopped: [pid()], unstopped: [pid()]}
end
```

### Edit 2 — `packages/foreman_server/lib/foreman_server/overwatch/worker_supervisor.ex`

a) After `alias ForemanServer.Overwatch.LaunchWorker` add
`alias ForemanServer.Overwatch.StopReport`.

b) Append before the module's final `end` (after `def list_pids_for_run(_), do: []`):

```elixir
  @doc """
  Terminate every live LaunchWorker of `run_id` and report the outcome.

  `DynamicSupervisor.terminate_child/2` removes the child spec, so a
  `:transient` relaunch cannot re-introduce the worker. Called when a run
  reaches a terminal state or is paused: `RunControl.cancel_agent/1` is not a
  substitute, because `RunExecutor.terminate/2` clears the RunControl entry
  before the terminal projection event is handled.
  """
  @spec stop_run_workers(String.t()) :: StopReport.t()
  def stop_run_workers(run_id) when is_binary(run_id) do
    pids = list_pids_for_run(run_id)

    {stopped, unstopped} =
      case Process.whereis(__MODULE__) do
        nil -> {[], pids}
        sup -> Enum.split_with(pids, &terminated?(sup, &1))
      end

    %StopReport{run_id: run_id, stopped: stopped, unstopped: unstopped}
  end

  defp terminated?(sup, pid) do
    case DynamicSupervisor.terminate_child(sup, pid) do
      :ok -> true
      {:error, _reason} -> not Process.alive?(pid)
    end
  end
```

### Edit 3 — `packages/foreman_server/lib/foreman_server/workflow/dispatcher.ex`

a) After `alias ForemanServer.RunControl` (~line 60) add
`alias ForemanServer.Overwatch.WorkerSupervisor`.

b) In `handle_run_terminated/3` replace lines 647-650:

```elixir
      if event_type in @agent_killing_terminal_event_types do
        RunControl.request(run_id, :cancel)
        RunControl.cancel_agent(run_id)
      end
```

with:

```elixir
      if event_type in @agent_killing_terminal_event_types do
        RunControl.request(run_id, :cancel)
        RunControl.cancel_agent(run_id)
        stop_run_workers_async(run_id, reason)
      end
```

c) In `handle_run_stopped/3`, after the `case RunControl.cancel_agent(run_id) do
… end` block (ends :694) and before `terminate_lease(run_id, "run_paused")`, insert:

```elixir
      stop_run_workers_async(run_id, "run_paused")
```

d) Add this helper after `handle_run_stopped/3`'s `end`, before
`defp run_paused?(run_id) do`:

```elixir
  # Detached so a slow terminate_child never blocks the projection subscriber.
  # `RunControl.cancel_agent/1` is not enough: `RunExecutor.terminate/2` clears
  # the run's RunControl entry, so the agent is usually already unreachable
  # there while the Overwatch worker is still alive.
  defp stop_run_workers_async(run_id, reason) do
    Task.start(fn ->
      case WorkerSupervisor.stop_run_workers(run_id).unstopped do
        [] ->
          :ok

        pids ->
          Logger.error(
            "ForemanServer.Workflow.Dispatcher: run #{run_id} (#{reason}) left " <>
              "#{length(pids)} Overwatch worker(s) running: #{inspect(pids)}"
          )
      end
    end)
  end
```

### Edit 4 — new `packages/foreman_server/test/foreman_server/overwatch/worker_supervisor_stop_test.exs`

`use ExUnit.Case, async: false`; `alias ForemanServer.Overwatch.WorkerSupervisor`.
The test app does not start `ForemanServer.Overwatch` (see sibling
`worker_supervisor_test.exs`), so start the registry and supervisor yourself.

Fake child + helper inside the test module:

```elixir
  defmodule FakeWorker do
    use GenServer

    def start_link(opts) do
      run_id = Keyword.fetch!(opts, :run_id)
      worker_id = Keyword.fetch!(opts, :worker_id)

      GenServer.start_link(__MODULE__, :ok,
        name:
          {:via, Registry,
           {ForemanServer.Overwatch.WorkerRegistry, "#{run_id}:#{worker_id}"}}
      )
    end

    @impl true
    def init(:ok), do: {:ok, %{}}
  end

  setup do
    start_supervised!({Registry, keys: :unique, name: ForemanServer.Overwatch.WorkerRegistry})
    start_supervised!({WorkerSupervisor, []})
    :ok
  end

  defp launch(run_id, worker_id) do
    {:ok, pid} =
      DynamicSupervisor.start_child(WorkerSupervisor, %{
        id: {FakeWorker, run_id, worker_id},
        start: {FakeWorker, :start_link, [[run_id: run_id, worker_id: worker_id]]},
        restart: :transient
      })

    pid
  end
```

Tests:

1. `"terminates every worker of the run and reports them stopped"` — launch
   `("run-a","w1")`, `("run-a","w2")`; `report = WorkerSupervisor.stop_run_workers("run-a")`;
   assert `Enum.sort(report.stopped) == Enum.sort([pid1, pid2])`,
   `report.unstopped == []`, `report.run_id == "run-a"`, and both pids dead.
2. `"leaves another run's workers alone"` — launch `("run-a","w1")` and
   `("run-b","w1")`; stop `"run-a"`; assert the run-b pid is alive and
   `WorkerSupervisor.list_pids_for_run("run-b") == [pid_b]`.
3. `"returns an empty report for a run with no workers"` —
   `assert %{stopped: [], unstopped: []} = WorkerSupervisor.stop_run_workers("run-none")`.

### Edit 5 — new `packages/foreman_server/test/foreman_server/workflow/dispatcher_worker_stop_test.exs`

`use ExUnit.Case, async: false`. Copy the `setup_all` block and the private
`ensure_started/2` helper verbatim from
`test/foreman_server/workflow/dispatcher_crash_recovery_test.exs`. In `setup`:

```elixir
    :ok = ForemanServer.DispatcherQuiesce.suspend!()
    start_supervised!({Registry, keys: :unique, name: ForemanServer.Overwatch.WorkerRegistry})
    start_supervised!({ForemanServer.Overwatch.WorkerSupervisor, []})
```

Reuse the same `FakeWorker` module and `launch/2` helper as edit 4.

Test `"RunFailed stops the run's registered worker"` (and an identical one with
`event_type: "RunCancelled"`):

```elixir
    run_id = "run-stop-#{System.unique_integer([:positive])}"
    pid = launch(run_id, "w1")

    envelope = %{event_type: "RunFailed", data: %{run_id: run_id, reason: "boom"}}
    {:noreply, _} = Dispatcher.handle_info({:projection_event, envelope}, %{pending: %{}})

    ForemanServer.TestSupport.Eventually.await(fn -> not Process.alive?(pid) end,
      message: "worker for #{run_id} still alive after RunFailed"
    )
```

No RunPaused case here: `handle_run_stopped/3` acts only when
`ProjectionStore.run(run_id).status == "paused"`, which needs a seeded run.

### Edit 6 — docs

- `docs/user-guide.md` §6 "Worker runtime and Overwatch", append to the
  "Current behavior" list: `- When a run reaches a terminal state (failed,
  cancelled, stuck, deleted) or is paused, the Dispatcher stops every
  LaunchWorker registered for that run; workers that survive the attempt are
  logged at :error naming the run.`
- `CLAUDE.md` (~line 65), append to the paragraph ending "`WorkerSupervisor.stop_worker/2`
  is cleanup, not a guard …": `The terminal/pause stop path is
  WorkerSupervisor.stop_run_workers/1, called from Workflow.Dispatcher;
  RunControl.cancel_agent/1 cannot replace it because RunExecutor.terminate/2
  clears the RunControl entry first.`

## 5. Verification

```
devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix format --check-formatted lib/foreman_server/overwatch/stop_report.ex lib/foreman_server/overwatch/worker_supervisor.ex lib/foreman_server/workflow/dispatcher.ex test/foreman_server/overwatch/worker_supervisor_stop_test.exs test/foreman_server/workflow/dispatcher_worker_stop_test.exs'

devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix test test/foreman_server/overwatch/worker_supervisor_stop_test.exs test/foreman_server/workflow/dispatcher_worker_stop_test.exs test/foreman_server/overwatch/worker_supervisor_test.exs test/foreman_server/overwatch_test.exs test/foreman_server/workflow/dispatcher_test.exs test/foreman_server/workflow/dispatcher_crash_recovery_test.exs --warnings-as-errors'
```

Success = both exit 0, 0 failures, no warnings. Then the full suite:
`devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix test --warnings-as-errors'`.

## 6. Out of scope — do NOT touch

- `lib/foreman_server/overwatch.ex` (no single-writer guard, no
  `Overwatch.stop_run_workers/1` wrapper).
- `overwatch/adapters/jido_harness_worker.ex`,
  `agent_runtime/jido_harness/driver.ex` (OS-level pi/claude cancellation is a
  separate task).
- `review/analyzer.ex` (reviewer-for-terminal-run behaviour).
- `run_executor.ex`, `run_control.ex`, existing `stop_worker/2` and
  `list_pids_for_run/1` behaviour, `boot_reconciliation.ex`.
- Any file under `docs/reports/foreman-beads:foreman:foreman-ws23g/`.
- No new commands, events, CLI verbs, routes or config keys.
