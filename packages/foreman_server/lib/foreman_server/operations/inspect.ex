defmodule ForemanServer.Operations.Inspect do
  @moduledoc "Read-only operator inspection helpers — view run state from the projection store."

  alias ForemanServer.ProjectionStore

  @spec run_state(String.t()) :: map() | nil
  def run_state(run_id) when is_binary(run_id) do
    ProjectionStore.run(run_id)
  end

  @spec list_active_runs() :: [map()]
  def list_active_runs do
    ProjectionStore.runs(filter: :active)
  end
end
