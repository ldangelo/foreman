defmodule ForemanServer.ProjectState do
  @moduledoc """
  Per-project state GenServer and the first child owned by
  `ForemanServer.ProjectSupervisor`.
  """

  use GenServer

  alias ForemanServer.Project

  @spec start_link(Project.t()) :: GenServer.on_start()
  def start_link(%Project{} = project) do
    GenServer.start_link(__MODULE__, project)
  end

  @spec child_spec(Project.t()) :: Supervisor.child_spec()
  def child_spec(%Project{id: id} = project) do
    %{
      id: id,
      start: {__MODULE__, :start_link, [project]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker
    }
  end

  @spec project(String.t()) :: Project.t() | nil
  def project(id) do
    case ForemanServer.ProjectRegistry.lookup(id) do
      nil ->
        nil

      supervisor_pid ->
        case Supervisor.which_children(supervisor_pid) do
          [{^id, pid, :worker, [__MODULE__]}] when is_pid(pid) -> GenServer.call(pid, :project)
          _ -> nil
        end
    end
  end

  @impl true
  def init(%Project{} = project) do
    {:ok, project}
  end

  @impl true
  def handle_call(:project, _from, project) do
    {:reply, project, project}
  end
end
