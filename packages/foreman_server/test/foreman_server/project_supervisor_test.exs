defmodule ForemanServer.ProjectSupervisorTest do
  use ExUnit.Case, async: false

  alias ForemanServer.{Project, ProjectRegistry, ProjectState, ProjectSupervisor}

  setup do
    {:ok, _} = Application.ensure_all_started(:foreman_server)
    cleanup_application_projects()
    on_exit(&cleanup_application_projects/0)

    assert Process.whereis(ForemanServer.ProjectDynamicSupervisor) != nil,
           "ForemanServer.ProjectDynamicSupervisor must be running for ProjectSupervisor tests"

    :ok
  end

  test "start_link/1 returns {:ok, pid} and auto-registers in :project_registry" do
    pid = start_supervised!({ProjectSupervisor, project("sup-1")}, id: make_ref())

    assert ProjectRegistry.lookup("sup-1") == pid
  end

  test "start_link/1 unregisters from Registry on exit" do
    supervisor_id = make_ref()
    pid = start_supervised!({ProjectSupervisor, project("sup-2")}, id: supervisor_id)

    assert ProjectRegistry.lookup("sup-2") == pid

    stop_supervised!(supervisor_id)

    assert :ok = wait_for_unregister("sup-2")
    assert ProjectRegistry.lookup("sup-2") == nil
  end

  test "start_link/1 children include ProjectState as the only child" do
    pid = start_supervised!({ProjectSupervisor, project("sup-3")}, id: make_ref())

    assert [{"sup-3", project_state_pid, :worker, [ProjectState]}] =
             Supervisor.which_children(pid)

    assert is_pid(project_state_pid)
  end

  test "ProjectState crash is restarted" do
    project = project("sup-4")
    supervisor_pid = start_supervised!({ProjectSupervisor, project}, id: make_ref())
    original_child_pid = child_pid!(supervisor_pid, "sup-4")

    Process.exit(original_child_pid, :kill)

    restarted_child_pid = wait_for_restarted_child(supervisor_pid, "sup-4", original_child_pid)

    assert restarted_child_pid != original_child_pid
    assert ProjectState.project("sup-4") == project
  end

  test "init/1 configures one_for_one restart limits" do
    project = project("sup-5")

    assert {:ok, {flags, [child_spec]}} = ProjectSupervisor.init(project)
    assert flags.strategy == :one_for_one
    assert flags.intensity == 5
    assert flags.period == 10
    assert child_spec.id == "sup-5"
    assert child_spec.start == {ProjectState, :start_link, [project]}
  end

  test "ProjectState is restarted with :permanent on normal exit" do
    project = project("sup-6")
    supervisor_pid = start_supervised!({ProjectSupervisor, project}, id: make_ref())
    original_child_pid = child_pid!(supervisor_pid, "sup-6")

    GenServer.stop(original_child_pid, :normal)

    restarted_child_pid = wait_for_restarted_child(supervisor_pid, "sup-6", original_child_pid)

    assert Process.alive?(supervisor_pid)
    assert restarted_child_pid != original_child_pid
    assert ProjectState.project("sup-6") == project
  end

  test "ProjectSupervisor survives five ProjectState crashes within the restart window" do
    project = project("sup-7")
    supervisor_pid = start_supervised!({ProjectSupervisor, project}, id: make_ref())

    Enum.reduce(1..5, child_pid!(supervisor_pid, "sup-7"), fn _, child_pid ->
      Process.exit(child_pid, :kill)
      restarted_child_pid = wait_for_restarted_child(supervisor_pid, "sup-7", child_pid)

      assert Process.alive?(supervisor_pid)
      assert ProjectRegistry.lookup("sup-7") == supervisor_pid

      restarted_child_pid
    end)
  end

  defp project(project_id) do
    %Project{id: project_id, path: "/tmp"}
  end

  defp child_pid!(supervisor_pid, project_id) do
    case Supervisor.which_children(supervisor_pid) do
      [{^project_id, pid, :worker, [ProjectState]}] when is_pid(pid) ->
        pid

      children ->
        flunk("expected ProjectState child for #{project_id}, got: #{inspect(children)}")
    end
  end

  defp wait_for_restarted_child(supervisor_pid, project_id, original_child_pid, attempts \\ 20)

  defp wait_for_restarted_child(_supervisor_pid, project_id, original_child_pid, 0) do
    flunk(
      "expected ProjectState child for #{project_id} to restart after #{inspect(original_child_pid)} exited"
    )
  end

  defp wait_for_restarted_child(supervisor_pid, project_id, original_child_pid, attempts) do
    case Supervisor.which_children(supervisor_pid) do
      [{^project_id, pid, :worker, [ProjectState]}]
      when is_pid(pid) and pid != original_child_pid ->
        pid

      _ ->
        Process.sleep(50)
        wait_for_restarted_child(supervisor_pid, project_id, original_child_pid, attempts - 1)
    end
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
