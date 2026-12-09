defmodule ForemanServer.Events.TaskRunTerminated do
  @moduledoc """
  Typed event emitted when a previously-bound run reaches a terminal
  state and the operator (or automated recovery) acknowledges that the
  run will never produce a `RunCompleted` / `RunFailed` event for the
  bound task.

  It unlocks `task.retry` so the same task can be re-approved and
  dispatched against a fresh run on boot.

  `outcome` is `"cancelled"` when the run ended on `RunCancelled` and is
  absent (`nil`) for every other terminal run. A cancelled run's executor
  stops without settling its task, so this event does it: the task becomes
  `failed` (`Aggregates.Task` and `ProjectionStore` fold it the same way),
  still bound to the run, so `task.retry` accepts it. A run that completed or
  failed is settled by its own executor and is only acknowledged here.
  """

  @enforce_keys [:task_id, :run_id]
  @type t :: %__MODULE__{
          task_id: String.t(),
          run_id: String.t(),
          reason: String.t() | nil,
          outcome: String.t() | nil,
          acknowledged_at: String.t() | nil,
          sequence: non_neg_integer() | nil
        }
  @derive Jason.Encoder
  defstruct [:task_id, :run_id, :reason, :outcome, :acknowledged_at, :sequence]
end
