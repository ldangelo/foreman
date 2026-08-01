defmodule ForemanServer.ProjectRegistry do
  @moduledoc "Loads configured projects and keeps a Registry-backed directory of active project supervisors."

  use GenServer

  alias ForemanServer.{Project, ProjectStore, ProjectSupervisor}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec via(String.t()) :: {:via, Registry, {:project_registry, String.t()}}
  def via(project_id), do: {:via, Registry, {:project_registry, project_id}}

  @spec lookup(String.t()) :: pid() | nil
  def lookup(project_id) do
    case Registry.lookup(:project_registry, project_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @spec active_project_ids() :: [String.t()]
  def active_project_ids do
    GenServer.call(__MODULE__, :active_project_ids)
  end

  @spec ensure_project(Project.t()) :: {:ok, pid()} | {:error, term()}
  def ensure_project(%Project{} = project) do
    GenServer.call(__MODULE__, {:ensure_project, project})
  end

  @impl true
  def init(_opts) do
    with {:ok, _seeded_projects, source} <- ProjectStore.load_projects(),
         {:ok, projects} <- ProjectStore.list(),
         {:ok, state} <- start_projects(projects, %{projects: %{}, source: source}) do
      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:active_project_ids, _from, state) do
    active_project_ids =
      Registry.select(:project_registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
      |> Enum.sort()

    {:reply, active_project_ids, state}
  end

  def handle_call({:ensure_project, %Project{} = project}, _from, state) do
    case start_project(project) do
      {:ok, pid} ->
        {:reply, {:ok, pid}, put_in(state.projects[project.id], project)}

      {:error, {:already_started, pid}} ->
        {:reply, {:ok, pid}, put_in(state.projects[project.id], project)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp start_projects(projects, state) do
    Enum.reduce_while(projects, {:ok, state}, fn project, {:ok, acc} ->
      case start_project(project) do
        {:ok, _pid} ->
          {:cont, {:ok, put_in(acc.projects[project.id], project)}}

        {:error, {:already_started, _pid}} ->
          {:cont, {:ok, put_in(acc.projects[project.id], project)}}

        {:error, :inactive_project} ->
          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, {:project_start_failed, project.id, reason}}}
      end
    end)
  end

  defp start_project(%Project{status: :inactive}), do: {:error, :inactive_project}

  defp start_project(%Project{} = project) do
    child_spec = Supervisor.child_spec({ProjectSupervisor, project}, id: project.id)
    DynamicSupervisor.start_child(ForemanServer.ProjectDynamicSupervisor, child_spec)
  end
end
