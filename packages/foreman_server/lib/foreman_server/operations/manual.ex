defmodule ForemanServer.Operations.Manual do
  @moduledoc "Operator-driven manual recovery/completion helpers — all mutations route through CommandRouter."

  alias ForemanServer.{CommandRouter, ProjectionStore}

  @spec mark_recovered(String.t()) :: {:ok, map()} | {:error, term()}
  def mark_recovered(run_id) when is_binary(run_id) do
    command = %{
      command_id: "mark_recovered:#{run_id}:#{System.unique_integer([:positive])}",
      command_type: "recovery.detected",
      payload: %{run_id: run_id, source: "operations.manual", detected_at: DateTime.utc_now()}
    }

    CommandRouter.handle(command)
  end

  @spec force_complete(String.t()) :: {:ok, map()} | {:error, term()}
  def force_complete(run_id) when is_binary(run_id) do
    with {:ok, project_id} <- run_project_id(run_id) do
      command = %{
        command_id: "force_complete:#{run_id}:#{System.unique_integer([:positive])}",
        command_type: "run.complete",
        payload: %{run_id: run_id, project_id: project_id}
      }

      CommandRouter.handle(command)
    end
  end

  defp run_project_id(run_id) do
    case ProjectionStore.run(run_id) do
      %{project_id: project_id} when is_binary(project_id) -> {:ok, project_id}
      %{"project_id" => project_id} when is_binary(project_id) -> {:ok, project_id}
      _ -> {:error, {:unknown_run, run_id}}
    end
  end
end
