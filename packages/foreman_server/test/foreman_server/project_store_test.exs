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

  test "list/0 uses the term-file only for project ids missing from the projection", %{
    project_store_path: project_store_path
  } do
    write_seed_file!(project_store_path, [
      project("alpha", "/legacy/alpha"),
      project("beta", "/legacy/beta")
    ])

    assert {:ok, _} =
             ProjectStore.dispatch(
               register_command("list-projected-alpha", "alpha", "/repo/alpha")
             )

    assert {:ok, listed_projects} = ProjectStore.list()

    assert Enum.map(listed_projects, &{&1.id, &1.path}) == [
             {"alpha", "/repo/alpha"},
             {"beta", "/legacy/beta"}
           ]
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

  test "load_projects/0 seeds application_env projects when no term-file exists" do
    Application.put_env(:foreman_server, :projects, [project("env-alpha", "/env/alpha")])

    assert {:ok, [%Project{id: "env-alpha", path: "/env/alpha"}], :application_env} =
             ProjectStore.load_projects()

    assert {:ok, %Project{id: "env-alpha", path: "/env/alpha"}} = ProjectStore.get("env-alpha")
    assert Enum.map(EventStore.all(), & &1.event_type) == ["ProjectRegistered"]
  end

  test "load_projects/0 seeds missing term-file projects and archives the seed file", %{
    project_store_path: project_store_path
  } do
    write_seed_file!(project_store_path, [project("file-alpha", "/file/alpha")])

    assert {:ok, [%Project{id: "file-alpha", path: "/file/alpha"}], :file} =
             ProjectStore.load_projects()

    refute File.exists?(project_store_path)
    assert File.exists?("#{project_store_path}.seeded")
    assert {:ok, %Project{id: "file-alpha", path: "/file/alpha"}} = ProjectStore.get("file-alpha")
    assert Enum.map(EventStore.all(), & &1.event_type) == ["ProjectRegistered"]
  end

  test "save_projects/1 persists projects through event sourcing instead of the term-file", %{
    project_store_path: project_store_path
  } do
    projects = [project("saved-alpha", "/saved/alpha")]

    assert :ok = ProjectStore.save_projects(projects)

    refute File.exists?(project_store_path)

    assert {:ok, %Project{id: "saved-alpha", path: "/saved/alpha"}} =
             ProjectStore.get("saved-alpha")

    assert Enum.map(EventStore.all(), & &1.event_type) == ["ProjectRegistered"]
  end

  test "save/2 registers new projects through CommandRouter and ProjectionStore" do
    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "ProjectRegistered", payload: payload}}} =
             ProjectStore.save("save-register", %{path: "/repo/save-register", status: :active})

    assert payload.project_id == "save-register"
    assert payload.status == "active"

    assert {:ok, %Project{id: "save-register", path: "/repo/save-register", status: :active}} =
             ProjectStore.get("save-register")
  end

  test "save/2 updates existing projected projects" do
    assert {:ok, _} =
             ProjectStore.dispatch(
               register_command("save-update-register", "alpha", "/repo/alpha")
             )

    assert {:ok,
            %{event: %ForemanServer.Event{event_type: "ProjectUpdated"}, projection: projection}} =
             ProjectStore.save("alpha", %{status: "paused", default_branch: "develop"})

    assert projection.projects["alpha"].status == "paused"
    assert projection.projects["alpha"].default_branch == "develop"
  end

  test "save/2 normalizes legacy atom statuses to aggregate strings" do
    assert {:ok, %{event: %ForemanServer.Event{payload: %{status: "active"}}}} =
             ProjectStore.save("status-active", %{path: "/repo/status-active", status: :active})

    assert {:ok, %{event: %ForemanServer.Event{payload: %{status: "archived"}}}} =
             ProjectStore.save("status-inactive", %{
               path: "/repo/status-inactive",
               status: :inactive
             })

    assert {:ok, %{event: %ForemanServer.Event{payload: %{status: "paused"}}}} =
             ProjectStore.save("status-paused", %{path: "/repo/status-paused", status: "paused"})
  end

  test "save/2 rejects an empty project_id without dispatching" do
    assert {:error, :invalid_project_id} =
             ProjectStore.save("", %{path: "/repo/empty", status: :active})

    assert [] = EventStore.all()
  end

  test "save/2 rejects a non-binary project_id without dispatching" do
    assert {:error, :invalid_project_id} = ProjectStore.save(nil, %{path: "/repo/nil"})
    assert {:error, :invalid_project_id} = ProjectStore.save(123, %{path: "/repo/int"})
    assert {:error, :invalid_project_id} = ProjectStore.save(:atom, %{path: "/repo/atom"})

    assert [] = EventStore.all()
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

  defp write_seed_file!(path, projects) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary(projects))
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
