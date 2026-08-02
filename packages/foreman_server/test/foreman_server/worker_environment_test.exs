defmodule ForemanServer.WorkerEnvironmentTest do
  use ExUnit.Case

  alias ForemanServer.{EventStore, ProjectionStore, WorkerEnvironment}

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-worker-env-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :event_log_path, Path.join(tmp_dir, "events.term.log"))

    on_exit(fn ->
      Application.stop(:foreman_server)
      Application.delete_env(:foreman_server, :event_log_path)
      File.rm_rf!(tmp_dir)
      Application.start(:foreman_server)
    end)

    assert :ok = Application.start(:foreman_server)
    :ok
  end

  describe "build_env_map/1" do
    test "returns empty map for unknown project" do
      assert WorkerEnvironment.build_env_map("missing-project") == %{}
    end

    test "returns flat string-to-string map for registered project" do
      register_project!("project-1", %{
        "DB_HOST" => "postgres://app/db",
        "LOG_LEVEL" => "info",
        "PORT" => 4000
      })

      env = WorkerEnvironment.build_env_map("project-1")

      assert env == %{
               "DB_HOST" => "postgres://app/db",
               "LOG_LEVEL" => "info",
               "PORT" => "4000"
             }
    end

    test "stringifies atom keys" do
      register_project!("project-atomic", %{log_level: "debug", region: :us_east_1})

      env = WorkerEnvironment.build_env_map("project-atomic")

      assert env["log_level"] == "debug"
      assert env["region"] == "us_east_1"
    end

    test "drops non-scalar values (maps, lists, tuples) deterministically" do
      register_project!("project-nested", %{
        scalar: "kept",
        nested_map: %{inner: "value"},
        nested_list: ["a", "b"],
        nested_tuple: {:ok, "value"},
        nil_value: nil
      })

      env = WorkerEnvironment.build_env_map("project-nested")

      assert env == %{"scalar" => "kept"}
    end

    test "strips forbidden host-secret keys (exact + prefix)" do
      register_project!("project-secrets", %{
        AWS_ACCESS_KEY_ID: "AKIAEXAMPLE",
        AWS_REGION: "us-east-1",
        GITHUB_TOKEN: "ghp_example",
        DATABASE_URL: "postgres://host/db",
        SSH_AUTH_SOCK: "/tmp/ssh-agent",
        NPM_TOKEN: "npm_example",
        SAFE_KEY: "keep"
      })

      env = WorkerEnvironment.build_env_map("project-secrets")

      refute Map.has_key?(env, "AWS_ACCESS_KEY_ID")
      refute Map.has_key?(env, "GITHUB_TOKEN")
      refute Map.has_key?(env, "DATABASE_URL")
      refute Map.has_key?(env, "SSH_AUTH_SOCK")
      refute Map.has_key?(env, "NPM_TOKEN")
      # AWS_REGION starts with AWS_ prefix and is also stripped.
      refute Map.has_key?(env, "AWS_REGION")
      assert env["SAFE_KEY"] == "keep"
    end

    test "config changes take effect on next call (no caching)" do
      register_project!("project-mutable", %{VERSION: "1"})

      assert WorkerEnvironment.build_env_map("project-mutable") == %{"VERSION" => "1"}

      update_project_config!("project-mutable", %{VERSION: "2"})

      assert WorkerEnvironment.build_env_map("project-mutable") == %{"VERSION" => "2"}
    end
  end

  describe "prepare/1 (existing API regression)" do
    test "still validates required binary project_id and run_id" do
      assert {:error, {:missing_or_invalid, :project_id}} =
               WorkerEnvironment.prepare(%{run_id: "r1", env: %{}})
    end

    test "preserves FOREMAN_PROJECT_ID / FOREMAN_RUN_ID injection" do
      {:ok, result} =
        WorkerEnvironment.prepare(%{
          project_id: "p1",
          run_id: "r1",
          env: %{"FOO" => "bar"},
          project_secrets: %{},
          run_secrets: %{}
        })

      assert result.env["FOREMAN_PROJECT_ID"] == "p1"
      assert result.env["FOREMAN_RUN_ID"] == "r1"
      assert result.env["FOO"] == "bar"
    end
  end

  defp register_project!(project_id, config) do
    {:ok, _} =
      EventStore.append(%{
        stream_id: "project:#{project_id}",
        event_type: "ProjectRegistered",
        payload: %{
          project_id: project_id,
          path: "/tmp/#{project_id}",
          status: "active",
          config: config
        },
        metadata: %{}
      })

    assert %{} != ProjectionStore.project(project_id)
  end

  defp update_project_config!(project_id, config) do
    {:ok, _} =
      EventStore.append(%{
        stream_id: "project:#{project_id}",
        event_type: "ProjectUpdated",
        payload: %{project_id: project_id, config: config},
        metadata: %{}
      })
  end
end
