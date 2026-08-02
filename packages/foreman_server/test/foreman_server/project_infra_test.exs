defmodule ForemanServer.ProjectInfraTest do
  use ExUnit.Case, async: false

  alias ForemanServer.{
    CommandRouter,
    Event,
    EventStore,
    Project,
    ProjectRegistry,
    ProjectState,
    ProjectSupervisor,
    ProjectionStore
  }

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-project-infra-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    project_store_path = Path.join(tmp_dir, "projects.term")
    event_log_path = Path.join(tmp_dir, "events.term.log")

    prior_env = %{
      project_store_path: fetch_env(:project_store_path),
      event_log_path: fetch_env(:event_log_path),
      projects: fetch_env(:projects),
      scheduler: fetch_env(:scheduler)
    }

    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :project_store_path, project_store_path)
    Application.put_env(:foreman_server, :event_log_path, event_log_path)
    Application.put_env(:foreman_server, :projects, [])

    Application.put_env(:foreman_server, :scheduler,
      auto_tick: false,
      event_triggered_ticks: false
    )

    {:ok, _} = Application.ensure_all_started(:foreman_server)
    cleanup_application_projects()

    on_exit(fn ->
      cleanup_application_projects()
      Application.stop(:foreman_server)
      restore_env(:project_store_path, prior_env.project_store_path)
      restore_env(:event_log_path, prior_env.event_log_path)
      restore_env(:projects, prior_env.projects)
      restore_env(:scheduler, prior_env.scheduler)
      File.rm_rf!(tmp_dir)
      {:ok, _} = Application.ensure_all_started(:foreman_server)
    end)

    assert Process.whereis(ForemanServer.ProjectDynamicSupervisor) != nil
    assert Registry.count(:project_registry) == 0
    assert EventStore.all() == []

    :ok
  end

  test "project.register command appends ProjectRegistered event" do
    project_id = "project-register-#{System.unique_integer([:positive])}"
    expected_stream_id = "project:#{project_id}"
    expected_path = "/tmp/#{project_id}"

    assert {:ok, %{event: %Event{event_type: "ProjectRegistered"}}} =
             CommandRouter.handle(%{
               command_id: "command-register-#{System.unique_integer([:positive])}",
               command_type: "project.register",
               payload: %{
                 project_id: project_id,
                 path: expected_path,
                 status: "active"
               }
             })

    assert [
             %Event{
               stream_id: ^expected_stream_id,
               event_type: "ProjectRegistered",
               payload: %{project_id: ^project_id, path: ^expected_path, status: "active"}
             }
           ] = EventStore.stream(expected_stream_id)
  end

  test "ProjectSupervisor restarts ProjectState on crash" do
    project_id = "project-restart-#{System.unique_integer([:positive])}"
    project = project(project_id)
    supervisor_pid = start_supervised!({ProjectSupervisor, project}, id: make_ref())
    original_child_pid = child_pid!(supervisor_pid, project_id)

    assert ProjectRegistry.lookup(project_id) == supervisor_pid

    Process.exit(original_child_pid, :kill)

    restarted_child_pid = wait_for_restarted_child(supervisor_pid, project_id, original_child_pid)

    assert restarted_child_pid != original_child_pid
    assert Process.alive?(supervisor_pid)
    assert Process.alive?(restarted_child_pid)
    assert ProjectRegistry.lookup(project_id) == supervisor_pid
    assert ProjectState.project(project_id) == project
  end

  test "ProjectRegistry.lookup returns supervisor pid for registered project" do
    project_id = "project-registry-#{System.unique_integer([:positive])}"
    supervisor_pid = start_supervised!({ProjectSupervisor, project(project_id)}, id: make_ref())

    assert is_pid(supervisor_pid)
    assert ProjectRegistry.lookup(project_id) == supervisor_pid
  end

  test "project.update persists config via event store; ProjectionStore reads it back" do
    project_id = "project-update-#{System.unique_integer([:positive])}"
    expected_path = "/tmp/#{project_id}"

    assert {:ok, %{event: %Event{event_type: "ProjectRegistered"}}} =
             CommandRouter.handle(%{
               command_id: "command-register-update-#{System.unique_integer([:positive])}",
               command_type: "project.register",
               payload: %{
                 project_id: project_id,
                 path: expected_path,
                 status: "active"
               }
             })

    assert {:ok,
            %{
              event: %Event{
                event_type: "ProjectUpdated",
                payload: %{project_id: ^project_id, config: %{key: "value"}}
              }
            }} =
             CommandRouter.handle(%{
               command_id: "command-update-#{System.unique_integer([:positive])}",
               command_type: "project.update",
               payload: %{
                 project_id: project_id,
                 config: %{key: "value"}
               }
             })

    assert Enum.any?(EventStore.stream("project:#{project_id}"), fn
             %Event{event_type: "ProjectUpdated", payload: %{config: %{key: "value"}}} -> true
             _ -> false
           end)

    assert %{
             project_id: ^project_id,
             path: ^expected_path,
             status: "active",
             config: %{key: "value"}
           } = ProjectionStore.project(project_id)
  end

  defp project(project_id) do
    %Project{id: project_id, path: "/tmp", status: "active"}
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
        |> Enum.each(fn {project_id, pid, _, _} ->
          :ok = DynamicSupervisor.terminate_child(ForemanServer.ProjectDynamicSupervisor, pid)
          :ok = wait_for_unregister(project_id)
        end)
    end
  end

  defp wait_for_unregister(project_id, attempts \\ 50)

  defp wait_for_unregister(project_id, 0) do
    case Registry.lookup(:project_registry, project_id) do
      [] ->
        :ok

      entries ->
        flunk("expected #{project_id} to unregister, still registered: #{inspect(entries)}")
    end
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

  defp fetch_env(key) do
    case Application.fetch_env(:foreman_server, key) do
      {:ok, value} -> {:ok, value}
      :error -> :error
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:foreman_server, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:foreman_server, key)
end
