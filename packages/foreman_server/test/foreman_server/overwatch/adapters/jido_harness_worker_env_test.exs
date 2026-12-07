defmodule ForemanServer.Overwatch.Adapters.JidoHarnessWorkerEnvTest do
  @moduledoc """
  Pins the only hop that delivers Foreman's worker env to a dispatched
  agent: `Overwatch.start_phase/2` forwards its computed env map to the
  adapter as `:env_map`, and this worker must fold it into the driver opts
  as `:env` so `Jido.Harness` overlays it onto the agent process.

  Without this, every `FOREMAN_*` export (`FOREMAN_ARTIFACT_PATH`,
  `BEADS_DB`, `TRD_SCOPE`, the planning document paths) is computed,
  attached to the launch, and then silently dropped — the agent runs with
  none of them set, which is how run-d6cdefe69706087e6bce5b1a10b95384
  reported `FOREMAN_PRD_PATH: unset/empty` while quoting the contract that
  names it.
  """

  use ExUnit.Case, async: true

  alias ForemanServer.Overwatch.Adapters.JidoHarnessWorker
  alias ForemanServer.WorkerEnvironment

  defp init_opts(extra) do
    [
      worker_id: "wkr-env-test",
      run_id: "run-env-test",
      provider: :pi,
      prompt: "/skill:ensemble-full-create-prd --foreman",
      driver_opts: [cwd: "/tmp", await_timeout: 1_000]
    ] ++ extra
  end

  # Unset markers are `false` (the base layer of `WorkerEnvironment.scrub_inherited/1`): `nil`
  # would be `""` through a stringifier, `false` is `"false"`, and either SETS the variable.
  defp scrubbed, do: WorkerEnvironment.scrub_inherited(%{})

  test "env_map is forwarded to the driver as :env, preserving existing driver opts" do
    env = %{"FOREMAN_TASK_TITLE" => "Implement durable run-log store", "BEADS_DB" => "/db"}

    assert {:ok, state} = JidoHarnessWorker.init(init_opts(env_map: env))

    assert Keyword.get(state.driver_opts, :env) == WorkerEnvironment.scrub_inherited(env)
    assert Keyword.get(state.driver_opts, :cwd) == "/tmp"
    assert Keyword.get(state.driver_opts, :await_timeout) == 1_000
  end

  test "an absent or empty env_map still yields exactly the scrub" do
    for opts <- [[], [env_map: %{}]] do
      assert {:ok, state} = JidoHarnessWorker.init(init_opts(opts))
      assert Keyword.fetch!(state.driver_opts, :env) == scrubbed()
    end
  end

  test "every inherited secret is a `false` entry, not nil and not a string" do
    assert {:ok, state} = JidoHarnessWorker.init(init_opts(env_map: %{"BEADS_DB" => "/db"}))
    env = Keyword.fetch!(state.driver_opts, :env)

    for name <- WorkerEnvironment.inherited_secret_names() do
      assert Map.fetch!(env, name) === false, "#{name} is not an unset marker"
    end

    # `:replace` would also clear PATH, HOME and the provider keys the agent needs.
    refute Keyword.has_key?(state.driver_opts, :env_mode)
    assert env["BEADS_DB"] == "/db"
  end

  test "a credential the caller names in env_map is kept, and an :env already in driver_opts survives" do
    opts =
      init_opts(env_map: %{"FOREMAN_API_SEAT_TOKEN" => "scoped-to-this-agent"})
      |> Keyword.update!(:driver_opts, &Keyword.put(&1, :env, %{"EXISTING" => "kept"}))

    assert {:ok, state} = JidoHarnessWorker.init(opts)
    env = Keyword.fetch!(state.driver_opts, :env)

    assert env["FOREMAN_API_SEAT_TOKEN"] == "scoped-to-this-agent"
    assert env["EXISTING"] == "kept"
    assert env["FOREMAN_API_OPERATOR_TOKEN"] === false
    assert env["SECRET_KEY_BASE"] === false
  end

  test "a non-map env_map raises rather than launching with a dropped env" do
    assert_raise ArgumentError, fn ->
      JidoHarnessWorker.init(init_opts(env_map: [{"FOREMAN_TASK_TITLE", "x"}]))
    end
  end
end
