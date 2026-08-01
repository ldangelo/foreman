defmodule ForemanServer.ProjectSupervisor do
  @moduledoc """
  OTP supervisor that owns the per-project process tree.
  Auto-registers in `:project_registry` via `ProjectRegistry.via(project_id)`.
  """

  use Supervisor

  alias ForemanServer.{Project, ProjectState}

  @spec start_link(Project.t()) :: Supervisor.on_start()
  def start_link(%Project{id: project_id} = project) do
    Supervisor.start_link(__MODULE__, project, name: via(project_id))
  end

  @impl true
  def init(%Project{} = project) do
    Supervisor.init([{ProjectState, project}],
      strategy: :one_for_one,
      max_restarts: 5,
      max_seconds: 10
    )
  end

  defp via(id), do: ForemanServer.ProjectRegistry.via(id)
end
