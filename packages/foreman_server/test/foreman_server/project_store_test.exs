defmodule ForemanServer.ProjectStoreTest do
  use ExUnit.Case, async: false

  alias ForemanServer.{EventStore, Project, ProjectStore, ProjectionStore}

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-project-store-test-#{System.unique_integer([:positive])}"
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

    on_exit(fn ->
      Application.stop(:foreman_server)
      restore_env(:project_store_path, prior_env.project_store_path)
      restore_env(:event_log_path, prior_env.event_log_path)
      restore_env(:projects, prior_env.projects)
      restore_env(:scheduler, prior_env.scheduler)
      File.rm_rf!(tmp_dir)
      {:ok, _} = Application.ensure_all_started(:foreman_server)
    end)

    {:ok, project_store_path: project_store_path, event_log_path: event_log_path}
  end

  test "dispatch/1 registers projects through CommandRouter and ProjectionStore" do
    assert {:ok,
            %{
              event: %ForemanServer.Event{event_type: "ProjectRegistered"},
              projection: projection
            }} =
             ProjectStore.dispatch(register_command("dispatch-register"))

    assert projection.projects["alpha"].path == "/repo/alpha"

    assert {:ok, %Project{id: "alpha", path: "/repo/alpha", status: :active}} =
             ProjectStore.get("alpha")

    assert Enum.map(EventStore.all(), & &1.event_type) == ["ProjectRegistered"]
  end

  test "dispatch/1 emits ProjectUpdated events" do
    assert {:ok, _} = ProjectStore.dispatch(register_command("dispatch-update-register"))

    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "ProjectUpdated"}, projection: projection}} =
             ProjectStore.dispatch(%{
               command_id: "dispatch-update",
               command_type: "project.update",
               payload: %{
                 project_id: "alpha",
                 status: "paused",
                 default_branch: "develop",
                 config: %{tier: "gold"},
                 health: %{ok: false}
               }
             })

    assert projection.projects["alpha"].status == "paused"
    assert projection.projects["alpha"].default_branch == "develop"
    assert projection.projects["alpha"].config.tier == "gold"
    assert projection.projects["alpha"].health == %{ok: false}

    assert {:ok,
            %Project{
              id: "alpha",
              status: :active,
              default_branch: "develop",
              config: %{tier: "gold"},
              health: %{ok: false}
            }} = ProjectStore.get("alpha")
  end

  test "dispatch/1 emits ProjectArchived events" do
    assert {:ok, _} = ProjectStore.dispatch(register_command("dispatch-archive-register"))

    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "ProjectArchived"}, projection: projection}} =
             ProjectStore.dispatch(%{
               command_id: "dispatch-archive",
               command_type: "project.archive",
               payload: %{project_id: "alpha", force: true}
             })

    assert projection.projects["alpha"].status == "archived"
    assert projection.projects["alpha"].archived_at
    assert {:ok, %Project{id: "alpha", status: :inactive}} = ProjectStore.get("alpha")
  end

  test "dispatch/1 rejects unsupported command types" do
    assert {:error, {:unsupported_command, "project.reactivate"}} =
             ProjectStore.dispatch(%{
               command_id: "dispatch-unsupported",
               command_type: "project.reactivate",
               payload: %{project_id: "alpha"}
             })
  end

  test "dispatch/1 rejects project.update without a project_id" do
    assert {:error, :missing_project_id} =
             ProjectStore.dispatch(%{
               command_id: "dispatch-missing-id",
               command_type: "project.update",
               payload: %{status: "paused"}
             })
  end

  test "list/0 reads projects from ProjectionStore" do
    assert {:ok, _} = ProjectStore.dispatch(register_command("list-one", "alpha", "/repo/alpha"))
    assert {:ok, _} = ProjectStore.dispatch(register_command("list-two", "beta", "/repo/beta"))

    assert {:ok, projects} = ProjectStore.list()

    assert Enum.map(projects, &{&1.id, &1.path}) == [
             {"alpha", "/repo/alpha"},
             {"beta", "/repo/beta"}
           ]
  end

  test "list/0 falls back to the term-file when the projection is empty", %{
    project_store_path: project_store_path
  } do
    projects = [project("legacy-alpha", "/legacy/alpha"), project("legacy-beta", "/legacy/beta")]

    assert :ok = ProjectStore.save_projects(projects)
    assert File.exists?(project_store_path)
    assert ProjectionStore.project_list() == []

    assert {:ok, listed_projects} = ProjectStore.list()
    assert Enum.map(listed_projects, &{&1.id, &1.path}) == Enum.map(projects, &{&1.id, &1.path})
  end

  test "list/0 returns an empty list when both projection and term-file are empty" do
    assert ProjectionStore.project_list() == []
    assert {:ok, []} = ProjectStore.list()
  end

  test "get/1 returns projected projects as Project structs" do
    assert {:ok, _} =
             ProjectStore.dispatch(register_command("get-existing", "alpha", "/repo/alpha"))

    assert {:ok,
            %Project{
              id: "alpha",
              path: "/repo/alpha",
              status: :active,
              default_branch: "main",
              config: %{max_agents: 3},
              health: %{ok: true, checks: ["git"]}
            }} = ProjectStore.get("alpha")
  end

  test "get/1 returns not_found for unknown ids" do
    assert {:error, :not_found} = ProjectStore.get("missing-project")
  end

  test "load_projects/0 returns application_env when no term-file exists" do
    assert {:ok, [], :application_env} = ProjectStore.load_projects()
  end

  test "load_projects/0 returns file-backed projects when the term-file exists" do
    projects = [project("file-alpha", "/file/alpha")]
    assert :ok = ProjectStore.save_projects(projects)

    assert {:ok, [%Project{id: "file-alpha", path: "/file/alpha"}], :file} =
             ProjectStore.load_projects()
  end

  test "save_projects/1 preserves legacy term-file persistence", %{
    project_store_path: project_store_path
  } do
    projects = [project("saved-alpha", "/saved/alpha")]

    assert :ok = ProjectStore.save_projects(projects)
    assert File.exists?(project_store_path)

    assert {:ok, [%Project{id: "saved-alpha", path: "/saved/alpha"}], :file} =
             ProjectStore.load_projects()
  end

  defp register_command(command_id, project_id \\ "alpha", path \\ "/repo/alpha") do
    %{
      command_id: command_id,
      command_type: "project.register",
      payload: %{
        project_id: project_id,
        path: path,
        status: "active",
        default_branch: "main",
        config: %{max_agents: 3},
        health: %{ok: true, checks: ["git"]}
      }
    }
  end

  defp project(project_id, path) do
    %Project{id: project_id, path: path}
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
