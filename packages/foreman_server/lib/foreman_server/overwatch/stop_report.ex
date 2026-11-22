defmodule ForemanServer.Overwatch.StopReport do
  @moduledoc """
  Result of `ForemanServer.Overwatch.WorkerSupervisor.stop_run_workers/1`.

  `stopped` lists the worker pids that are no longer alive; `unstopped` lists
  the pids that could not be terminated. Callers log `unstopped` — a non-empty
  list means an agent is still running against a run that has already reached
  a terminal or paused state.
  """

  @enforce_keys [:run_id, :stopped, :unstopped]
  defstruct [:run_id, :stopped, :unstopped]

  @type t :: %__MODULE__{
          run_id: String.t(),
          stopped: [pid()],
          unstopped: [pid()]
        }
end
