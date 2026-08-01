defmodule ForemanServerTest do
  use ExUnit.Case

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "foreman-server-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    project_store_path = Path.join(tmp_dir, "projects.term")
    event_log_path = Path.join(tmp_dir, "events.term.log")

    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :project_store_path, project_store_path)
    Application.put_env(:foreman_server, :event_log_path, event_log_path)

    Application.put_env(:foreman_server, :scheduler,
      auto_tick: false,
      event_triggered_ticks: false
    )

    on_exit(fn ->
      Application.stop(:foreman_server)
      Application.delete_env(:foreman_server, :project_store_path)
      Application.delete_env(:foreman_server, :event_log_path)
      Application.delete_env(:foreman_server, :scheduler)
      File.rm_rf!(tmp_dir)
      Application.start(:foreman_server)
    end)

    {:ok,
     tmp_dir: tmp_dir, project_store_path: project_store_path, event_log_path: event_log_path}
  end

  test "loads configured projects and starts project supervisors", %{
    project_store_path: project_store_path
  } do
    projects = [
      %ForemanServer.Project{id: "alpha", path: "/tmp/alpha"},
      %ForemanServer.Project{id: "beta", path: "/tmp/beta"}
    ]

    write_seed_file!(project_store_path, projects)
    assert :ok = Application.start(:foreman_server)

    assert ForemanServer.active_projects() == ["alpha", "beta"]
    assert %ForemanServer.Project{id: "alpha"} = ForemanServer.ProjectState.project("alpha")
    assert %ForemanServer.Project{id: "beta"} = ForemanServer.ProjectState.project("beta")
  end

  test "projects remain active across two restarts after the term-file seed is consumed", %{
    project_store_path: project_store_path
  } do
    write_seed_file!(project_store_path, [
      %ForemanServer.Project{id: "alpha", path: "/tmp/alpha"},
      %ForemanServer.Project{id: "beta", path: "/tmp/beta"}
    ])

    assert :ok = Application.start(:foreman_server)
    refute File.exists?(project_store_path)
    assert File.exists?("#{project_store_path}.seeded")
    assert ForemanServer.active_projects() == ["alpha", "beta"]

    Application.stop(:foreman_server)
    assert :ok = Application.start(:foreman_server)
    assert ForemanServer.active_projects() == ["alpha", "beta"]

    Application.stop(:foreman_server)
    assert :ok = Application.start(:foreman_server)
    assert ForemanServer.active_projects() == ["alpha", "beta"]
  end

  test "records validated command outcomes as durable events and projections", %{
    event_log_path: event_log_path
  } do
    assert :ok = Application.start(:foreman_server)

    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "CommandAccepted"}, projection: projection}} =
             ForemanServer.handle_command(%{command_id: "cmd-1", command_type: "task.create"})

    assert projection.commands["cmd-1"].status == "accepted"
    assert File.exists?(event_log_path)

    assert [
             %ForemanServer.Event{
               event_type: "CommandAccepted",
               stream_id: "command:cmd-1",
               stream_version: 1,
               schema_version: 1,
               payload: %{command_id: "cmd-1"}
             }
           ] = ForemanServer.EventStore.all()
  end

  test "rebuilds projection state from durable event log after restart" do
    assert :ok = Application.start(:foreman_server)

    assert {:ok, _result} =
             ForemanServer.handle_command(%{
               command_id: "cmd-restart",
               command_type: "task.approve"
             })

    Application.stop(:foreman_server)
    assert :ok = Application.start(:foreman_server)

    snapshot = ForemanServer.ProjectionStore.snapshot()
    assert snapshot.commands["cmd-restart"].command_type == "task.approve"
    assert snapshot.last_sequence == 1
  end

  test "project registration projects path status default branch config and health" do
    assert :ok = Application.start(:foreman_server)

    assert {:ok,
            %{
              event: %ForemanServer.Event{event_type: "ProjectRegistered"},
              projection: projection
            }} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project",
               command_type: "project.register",
               payload: %{
                 project_id: "alpha",
                 path: "/repo/alpha",
                 status: "active",
                 default_branch: "main",
                 config: %{max_agents: 3},
                 health: %{ok: true, checks: ["git"]}
               }
             })

    assert projection.projects["alpha"] == %{
             project_id: "alpha",
             path: "/repo/alpha",
             status: "active",
             default_branch: "main",
             config: %{max_agents: 3},
             health: %{ok: true, checks: ["git"]},
             updated_at: projection.projects["alpha"].updated_at
           }
  end

  test "project update and archive commands mutate project projection" do
    assert :ok = Application.start(:foreman_server)

    assert {:ok, %{event: %ForemanServer.Event{event_type: "ProjectRegistered"}}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project-register",
               command_type: "project.register",
               payload: %{
                 project_id: "alpha",
                 path: "/repo/alpha",
                 status: "active",
                 default_branch: "main",
                 config: %{name: "Alpha"}
               }
             })

    assert {:ok,
            %{
              event: %ForemanServer.Event{event_type: "ProjectUpdated"},
              projection: projection
            }} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project-update",
               command_type: "project.update",
               payload: %{
                 project_id: "alpha",
                 name: "Renamed",
                 status: "paused",
                 default_branch: "dev"
               }
             })

    assert projection.projects["alpha"].status == "paused"
    assert projection.projects["alpha"].default_branch == "dev"
    assert projection.projects["alpha"].config.name == "Renamed"

    assert {:ok,
            %{
              event: %ForemanServer.Event{event_type: "ProjectArchived"},
              projection: projection
            }} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project-archive",
               command_type: "project.archive",
               payload: %{project_id: "alpha", force: true}
             })

    assert projection.projects["alpha"].status == "archived"
    assert projection.projects["alpha"].archived_at
  end

  test "project update/archive fail closed for unknown project" do
    assert :ok = Application.start(:foreman_server)

    assert {:error, {:not_found, :project, "missing"}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project-update-missing",
               command_type: "project.update",
               payload: %{project_id: "missing", name: "Missing"}
             })

    assert {:error, {:not_found, :project, "missing"}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-project-archive-missing",
               command_type: "project.archive",
               payload: %{project_id: "missing"}
             })
  end

  test "task lifecycle commands update event and projection state atomically" do
    assert :ok = Application.start(:foreman_server)

    assert {:ok, %{event: %ForemanServer.Event{event_type: "TaskCreated"}}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-task-create",
               command_type: "task.create",
               payload: %{task_id: "task-1", project_id: "alpha", title: "Build server"}
             })

    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "TaskUpdated"}, projection: projection}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-task-approve",
               command_type: "task.approve",
               payload: %{task_id: "task-1"}
             })

    assert projection.tasks["task-1"].status == "ready"

    assert {:ok, %{projection: projection}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-task-note",
               command_type: "task.annotate",
               payload: %{task_id: "task-1", body: "ready for dispatch", author: "test"}
             })

    assert [%{body: "ready for dispatch", author: "test"}] =
             projection.tasks["task-1"].annotations

    assert {:ok, %{projection: projection}} =
             ForemanServer.handle_command(%{
               command_id: "cmd-task-close",
               command_type: "task.close",
               payload: %{task_id: "task-1"}
             })

    assert projection.tasks["task-1"].status == "closed"
  end

  test "dispatchable tasks exclude ready tasks with open blockers" do
    assert :ok = Application.start(:foreman_server)

    assert {:ok, _} =
             ForemanServer.handle_command(%{
               command_id: "cmd-blocker",
               command_type: "task.create",
               payload: %{task_id: "blocker", status: "ready", project_id: "test"}
             })

    assert {:ok, _} =
             ForemanServer.handle_command(%{
               command_id: "cmd-dependent",
               command_type: "task.create",
               payload: %{
                 task_id: "dependent",
                 status: "ready",
                 dependencies: ["blocker"],
                 project_id: "test"
               }
             })

    assert Enum.map(ForemanServer.ProjectionStore.dispatchable_tasks(), & &1.task_id) == [
             "blocker"
           ]

    assert {:ok, _} =
             ForemanServer.handle_command(%{
               command_id: "cmd-close-blocker",
               command_type: "task.close",
               payload: %{task_id: "blocker"}
             })

    assert Enum.map(ForemanServer.ProjectionStore.dispatchable_tasks(), & &1.task_id) == [
             "dependent"
           ]
  end

  defp write_seed_file!(path, projects) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary(projects))
  end
end
