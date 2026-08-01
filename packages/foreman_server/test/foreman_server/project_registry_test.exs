defmodule ForemanServer.ProjectRegistryTest do
  use ExUnit.Case, async: false

  alias ForemanServer.{Project, ProjectRegistry, ProjectState, ProjectSupervisor}

  setup do
    {:ok, _} = Application.ensure_all_started(:foreman_server)
    cleanup_application_projects()
    on_exit(&cleanup_application_projects/0)

    assert Registry.count(:project_registry) == 0
    :ok
  end

  test "via/1 returns the Registry via tuple" do
    assert ProjectRegistry.via("proj-1") == {:via, Registry, {:project_registry, "proj-1"}}
  end

  test "lookup/1 returns nil for unknown project_id" do
    assert ProjectRegistry.lookup("nonexistent") == nil
  end

  test "lookup/1 returns the registered supervisor pid" do
    pid = start_project_supervisor("test-1")

    assert is_pid(pid)
    assert ProjectRegistry.lookup("test-1") == pid
  end

  test "active_project_ids/0 reflects Registry contents" do
    start_project_supervisor("proj-2")
    start_project_supervisor("proj-1")

    assert ProjectRegistry.active_project_ids() == ["proj-1", "proj-2"]
  end

  test "active_project_ids/0 returns empty list when no projects registered" do
    assert Registry.count(:project_registry) == 0
    assert ProjectRegistry.active_project_ids() == []
  end

  test "supervisor exit removes from Registry" do
    supervisor_id = make_ref()
    pid = start_supervised!({ProjectSupervisor, project("exit-1")}, id: supervisor_id)

    assert ProjectRegistry.lookup("exit-1") == pid

    stop_supervised!(supervisor_id)

    assert :ok = wait_for_unregister("exit-1")
    assert ProjectRegistry.lookup("exit-1") == nil
  end

  test "ensure_project/1 still works and registers the supervisor" do
    assert {:ok, pid} = ProjectRegistry.ensure_project(project("ep-1"))
    assert ProjectRegistry.lookup("ep-1") == pid
  end

  test "ensure_project/1 starts a supervisor with a ProjectState child" do
    assert {:ok, pid} = ProjectRegistry.ensure_project(project("ep-1-child"))

    assert [{"ep-1-child", project_state_pid, :worker, [ProjectState]}] =
             Supervisor.which_children(pid)

    assert is_pid(project_state_pid)
  end

  test "ensure_project/1 returns existing pid on :already_started" do
    assert {:ok, pid} = ProjectRegistry.ensure_project(project("ep-2"))
    assert {:ok, ^pid} = ProjectRegistry.ensure_project(project("ep-2"))
  end

  defp start_project_supervisor(project_id) do
    start_supervised!({ProjectSupervisor, project(project_id)}, id: make_ref())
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

  defp wait_for_unregister(project_id, attempts \\ 50)

  defp wait_for_unregister(project_id, 0) do
    Registry.lookup(:project_registry, project_id)
  end

  defp wait_for_unregister(project_id, attempts) do
    case Registry.lookup(:project_registry, project_id) do
      [] ->
        :ok

      _ ->
        Process.sleep(10)
        wait_for_unregister(project_id, attempts - 1)
    end
  end
end
