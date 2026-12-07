defmodule ForemanServer.Overwatch.Adapters.JidoHarnessWorkerEnvScrubTest do
  @moduledoc """
  A worker's environment is the server's ambient environment overlaid with the computed map, and
  the server process holds its API credentials. This launches a REAL child process with the env
  the worker hands the harness and reads what the child sees, because a map that names a variable
  proves nothing about the process the harness starts (the overlay is where the leak was).

  `async: false`: it sets variables in the test VM's own environment, which every other test
  would see.
  """

  use ExUnit.Case, async: false

  alias ForemanServer.Overwatch.Adapters.JidoHarnessWorker
  alias ForemanServer.WorkerEnvironment

  # Whether each of the four secrets is set in the child, then PATH and HOME, then FOREMAN_RUN_ID
  # (an entry the run itself sets), `|`-separated. Presence, not value: the harness redacts
  # secret-looking values in a child's output, so a value cannot be compared.
  @script ~S"""
  chk() { [ -n "$(printenv "$1")" ] && echo set || echo unset; }
  printf '%s|%s|%s|%s|%s|%s|%s' "$(chk FOREMAN_API_OPERATOR_TOKEN)" "$(chk FOREMAN_API_TOKEN)" "$(chk FOREMAN_API_SEAT_TOKEN)" "$(chk SECRET_KEY_BASE)" "$(chk PATH)" "$(chk HOME)" "${FOREMAN_RUN_ID-unset}"
  """

  setup do
    names = WorkerEnvironment.inherited_secret_names()
    previous = Map.new(names, &{&1, System.get_env(&1)})
    for name <- names, do: System.put_env(name, "ambient-secret-for-#{name}")

    on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    :ok
  end

  # What a child started with the env the worker hands the driver prints.
  defp child_sees(env_map) do
    assert {:ok, state} =
             JidoHarnessWorker.init(
               worker_id: "wkr-scrub-test",
               run_id: "run-scrub-test",
               provider: :pi,
               prompt: "unused",
               driver_opts: [],
               env_map: env_map
             )

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", @script],
               env: Keyword.fetch!(state.driver_opts, :env),
               stdin: false
             })

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, events} = Jido.Harness.Process.replay(id, limit: 50)

    events |> Enum.filter(&(&1.type == :stdout)) |> Enum.map_join(& &1.data)
  end

  test "the agent process sees none of the server's secrets, and still has PATH, HOME and the run's own entries" do
    assert child_sees(%{"FOREMAN_RUN_ID" => "run-1"}) == "unset|unset|unset|unset|set|set|run-1"
  end

  test "an absent env_map scrubs the same way" do
    assert child_sees(nil) == "unset|unset|unset|unset|set|set|unset"
  end

  test "a credential handed over on purpose reaches the agent; the others stay unset" do
    assert child_sees(%{"FOREMAN_API_SEAT_TOKEN" => "scoped-to-this-agent"}) ==
             "unset|unset|set|unset|set|set|unset"
  end

  # TRD-AMC-21: nothing handed to the agent authenticates as the operator. The server's operator
  # token is the one `MCP.Auth` accepts; the child reports (match/nomatch, never the value, which
  # the harness would redact) whether any of the four credential names still equals it.
  test "no credential name in the agent's environment holds a value MCP.Auth accepts as the operator" do
    operator = "ambient-secret-for-FOREMAN_API_OPERATOR_TOKEN"
    previous = Application.get_env(:foreman_server, :api_bearer_token)
    Application.put_env(:foreman_server, :api_bearer_token, operator)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:foreman_server, :api_bearer_token, previous),
        else: Application.delete_env(:foreman_server, :api_bearer_token)
    end)

    assert :ok = ForemanServer.MCP.Auth.verify_token(operator)

    script =
      ~s"""
      for n in #{Enum.join(WorkerEnvironment.inherited_secret_names(), " ")}; do
        [ "$(printenv "$n")" = "#{operator}" ] && printf 'match ' || printf 'nomatch '
      done
      """

    assert {:ok, state} =
             JidoHarnessWorker.init(
               worker_id: "wkr-amc21",
               run_id: "run-amc21",
               provider: :pi,
               prompt: "unused",
               driver_opts: [],
               env_map: %{}
             )

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", script],
               env: Keyword.fetch!(state.driver_opts, :env),
               stdin: false
             })

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, events} = Jido.Harness.Process.replay(id, limit: 50)
    out = events |> Enum.filter(&(&1.type == :stdout)) |> Enum.map_join(& &1.data)

    assert out =~ "nomatch"
    refute out =~ ~r/(^|\s)match/
  end
end
