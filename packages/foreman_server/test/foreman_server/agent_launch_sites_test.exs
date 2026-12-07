defmodule ForemanServer.AgentLaunchSitesTest do
  @moduledoc """
  Every `lib/` file that starts a harness run or builds a harness `RunRequest` must be accounted for
  in the scrub of the server's credentials (TRD-2026-94f379ec DP-12, TRD-AMC-23): it either calls
  `WorkerEnvironment.scrub_inherited/1` on the env it hands the harness, or it is a pass-through whose
  env arrives from a site that does. A new launch path therefore fails here until it is wired or
  classified, which is what stops the next agent launch from inheriting the server's operator
  token by default. The compiler cannot enforce this: a launch path with no `env:` compiles fine.
  """

  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)

  # Build the request themselves, so each one scrubs its own env.
  @request_builders ~w(
    foreman_server/coordinator/agent/harness.ex
    foreman_server/exec/agent_runner.ex
    foreman_server/review/evaluator/agent.ex
  )

  # Start a run or session but never compose an agent env of their own.
  @pass_through %{
    "foreman_server/agent_runtime/jido_harness/driver.ex" =>
      "its :env arrives from JidoHarnessWorker.put_env/2, which scrubs it",
    "foreman_server/agent_runtime/jido_harness/detached_run.ex" =>
      "starts the request its callers (the coordinator, the review evaluator) built",
    "foreman_server/agent_runtime/jido_harness/session.ex" =>
      "no env: an approval-timeout session"
  }

  # The supervised worker's last hop: workflow phases of every kind and the scripted jobsite
  # launch both reach the harness through it.
  @worker_hop "foreman_server/overwatch/adapters/jido_harness_worker.ex"

  @launches ~r/RunRequest\.new\(|\bRun\.start\(|UpstreamSession\.start\(|Jido\.Harness\.run\(/
  @scrub "WorkerEnvironment.scrub_inherited("

  # Source with whole-line comments removed, so a comment that mentions a launch is not one.
  defp code(rel) do
    @lib
    |> Path.join(rel)
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&String.match?(&1, ~r/^\s*#/))
    |> Enum.join("\n")
  end

  defp launch_files do
    @lib
    |> Path.join("**/*.ex")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, @lib))
    |> Enum.filter(&String.match?(code(&1), @launches))
    |> Enum.sort()
  end

  test "the files that start a harness run are exactly the classified ones" do
    expected = Enum.sort(@request_builders ++ Map.keys(@pass_through))

    assert launch_files() == expected, """
    The set of lib/ files that start a harness run or build a RunRequest changed.

    A new one must pass its env through WorkerEnvironment.scrub_inherited/1 (add it to
    @request_builders) or be a pass-through whose env comes from a site that does (add it to
    @pass_through with the reason). Otherwise it launches an agent that inherits the server's
    operator token, seat token and signing key.
    """
  end

  test "every file that builds a RunRequest scrubs the env it hands the harness" do
    for rel <- @request_builders do
      assert code(rel) =~ @scrub, "#{rel} builds a RunRequest without scrub_inherited/1"
    end
  end

  test "the supervised worker's last hop scrubs" do
    assert code(@worker_hop) =~ @scrub
  end

  test "the check can fail: a launch without the scrub is not accepted" do
    unscrubbed = "attrs = %{prompt: p}\nRunRequest.new(attrs)"

    assert Regex.match?(@launches, unscrubbed)
    refute unscrubbed =~ @scrub
  end
end
