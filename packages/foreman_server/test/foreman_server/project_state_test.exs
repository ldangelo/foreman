defmodule ForemanServer.ProjectStateTest do
  use ExUnit.Case, async: false

  alias ForemanServer.{Project, ProjectState, ProjectSupervisor}

  setup do
    {:ok, _} = Application.ensure_all_started(:foreman_server)
    cleanup_application_projects()
    on_exit(&cleanup_application_projects/0)

    assert Process.whereis(ForemanServer.ProjectDynamicSupervisor) != nil
    :ok
  end

  test "start_link/1 starts a GenServer that holds project state" do
    project = project("ps-1")
    pid = start_supervised!({ProjectState, project}, id: make_ref())

    assert is_pid(pid)
    assert :sys.get_state(pid) == project
    assert GenServer.call(pid, :project) == project
  end

  test "project/1 returns the registered project through the supervisor child" do
    project = project("ps-2")
    start_supervised!({ProjectSupervisor, project}, id: make_ref())

    assert ProjectState.project("ps-2") == project
  end

  test "project/1 returns nil for unknown project_id" do
    assert ProjectState.project("nonexistent") == nil
  end

  test "child_spec/1 declares permanent worker restart semantics" do
    project = project("ps-3")

    assert %{
             id: "ps-3",
             start: {ProjectState, :start_link, [^project]},
             restart: :permanent,
             shutdown: 5_000,
             type: :worker
           } = ProjectState.child_spec(project)
  end

  test "child_spec/1 uses project.id as the child id" do
    assert ProjectState.child_spec(project("ps-4")).id == "ps-4"
  end

  defp project(project_id) do
    %Project{id: project_id, path: "/tmp"}
  end

  defp cleanup_application_projects do
    case Process.whereis(ForemanServer.ProjectDynamicSupervisor) do
      nil ->
        :ok

      _pid ->
        ForemanServer.ProjectDynamicSupervisor
        |> DynamicSupervisor.which_children()
        |> Enum.each(fn {_, pid, _, _} ->
          :ok = DynamicSupervisor.terminate_child(ForemanServer.ProjectDynamicSupervisor, pid)
        end)
    end
  end
end
