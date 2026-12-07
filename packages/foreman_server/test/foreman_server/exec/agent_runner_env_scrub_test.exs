defmodule ForemanServer.Exec.AgentRunnerEnvScrubTest do
  @moduledoc """
  The jobsite direct runner builds its own `RunRequest`, and the env it hands the harness is the
  server's ambient env plus this map, so it scrubs the server's credentials (TRD-2026-94f379ec
  TRD-AMC-22). It does so AFTER `merged_env/2` stringified the env and after
  `agent_cli_path/3` received it: that provider writes a Docker env-file from the env, where a
  `false` marker would come out as the string `"false"` and SET the variable.

  A real iteration: a stub harness adapter records the request it was handed, and the fake sandbox
  provider records the env it was given first.
  """

  use ExUnit.Case, async: false

  alias ForemanServer.Exec.{Agent, AgentRunner, Sandbox, Worktree}
  alias ForemanServer.WorkerEnvironment
  alias Jido.Harness.{Adapter, AdapterSpec, Capabilities, Event, ProviderStatus}

  defmodule Stub do
    @moduledoc false
    @behaviour Adapter

    @impl true
    def spec do
      %AdapterSpec{
        provider: :pi,
        name: "agent-runner env-scrub stub",
        executable: "stub",
        capabilities: %Capabilities{streaming?: true, resume?: true},
        normalized_options: [],
        provider_options: []
      }
    end

    @impl true
    def status(_config) do
      {:ok,
       %ProviderStatus{
         provider: :pi,
         installed: true,
         compatible: true,
         authenticated: true,
         smoke_ready: true,
         capabilities: %Capabilities{streaming?: true, resume?: true},
         executable: "stub"
       }}
    end

    @impl true
    def run(request, _context) do
      send(
        Application.fetch_env!(:jido_harness, :runner_env_scrub_test_pid),
        {:stub_run, request}
      )

      {:ok,
       [
         Event.new!(provider: :pi, type: :output_text_final, payload: %{"text" => "done"}),
         Event.new!(provider: :pi, type: :run_completed, payload: %{})
       ]}
    end
  end

  defmodule FakeSandboxProvider do
    @moduledoc false

    # `AgentRunner` calls `provider.agent_cli_path(state, binary, env)`; the docker provider writes
    # its env-file from this env.
    def agent_cli_path(test_pid, _binary, env) do
      send(test_pid, {:cli_path_env, env})
      {:ok, nil}
    end
  end

  setup do
    original = Application.get_env(:jido_harness, :providers, %{})
    original_pid = Application.get_env(:jido_harness, :runner_env_scrub_test_pid)
    Application.put_env(:jido_harness, :providers, %{pi: Stub})
    Application.put_env(:jido_harness, :runner_env_scrub_test_pid, self())

    on_exit(fn ->
      Application.put_env(:jido_harness, :providers, original)

      if original_pid,
        do: Application.put_env(:jido_harness, :runner_env_scrub_test_pid, original_pid),
        else: Application.delete_env(:jido_harness, :runner_env_scrub_test_pid)
    end)

    :ok
  end

  defp sandbox do
    %Sandbox{
      jobsite_id: "jobsite-env-scrub",
      provider: FakeSandboxProvider,
      state: self(),
      worktree: %Worktree{
        repo_path: __DIR__,
        path: __DIR__,
        branch: "b",
        strategy: :head,
        base_sha: "0"
      },
      sandbox_repo_path: "/workspace",
      config: %{env: %{FROM_SANDBOX: "s"}}
    }
  end

  defp iterate(agent_env) do
    agent = %Agent{provider: :pi, env: agent_env}

    assert {:ok, _result} =
             AgentRunner.run(agent, "ping", sandbox(),
               completion_timeout_ms: 1_000,
               idle_timeout_ms: 5_000
             )

    assert_receive {:cli_path_env, cli_env}, 2_000
    assert_receive {:stub_run, request}, 2_000
    {cli_env, request}
  end

  test "the request's env carries the scrub, and the sandbox provider saw only plain strings" do
    {cli_env, request} = iterate(%{"ALLOWED" => "a"})
    plain = %{"FROM_SANDBOX" => "s", "ALLOWED" => "a"}

    # What the docker env-file is written from: exactly the strings it held before this change.
    assert cli_env == plain
    refute Enum.any?(Map.values(cli_env), &(&1 in [false, "false", ""]))

    assert request.env == WorkerEnvironment.scrub_inherited(plain)

    for name <- WorkerEnvironment.inherited_secret_names() do
      assert request.env[name] === false, "#{name} is not an unset marker in the request"
    end

    assert request.env_mode == :overlay
  end

  test "an allowlisted agent env entry for a secret name is kept; the other names stay unset" do
    {cli_env, request} = iterate(%{"FOREMAN_API_SEAT_TOKEN" => "scoped-to-this-agent"})

    assert cli_env["FOREMAN_API_SEAT_TOKEN"] == "scoped-to-this-agent"
    assert request.env["FOREMAN_API_SEAT_TOKEN"] == "scoped-to-this-agent"
    assert request.env["FOREMAN_API_OPERATOR_TOKEN"] === false
    assert request.env["SECRET_KEY_BASE"] === false
  end
end
