defmodule ForemanServer.WorkerEnvironmentScrubTest do
  @moduledoc """
  `WorkerEnvironment.scrub_inherited/1`: the one place the server's own credentials are unset for
  an agent launch (TRD-2026-94f379ec DP-12). The unset marker is `false`, never `nil` and never a
  string: a stringifier (`to_string/1`) makes `nil` `""` and `false` `"false"`, and either SETS
  the variable, so the marker is only added after the last stringification of a launch path.
  """

  use ExUnit.Case, async: true

  alias ForemanServer.WorkerEnvironment

  @names ~w(FOREMAN_API_OPERATOR_TOKEN FOREMAN_API_TOKEN FOREMAN_API_SEAT_TOKEN SECRET_KEY_BASE)

  test "the inherited names are the operator token (under both of its names), the seat token and the signing key" do
    assert Enum.sort(WorkerEnvironment.inherited_secret_names()) == Enum.sort(@names)
  end

  test "an empty env scrubs to exactly one false entry per name" do
    assert WorkerEnvironment.scrub_inherited(%{}) == Map.new(@names, &{&1, false})
  end

  test "every other entry is untouched, and a value is never turned into a marker" do
    env = %{"PATH" => "/bin", "FOREMAN_RUN_ID" => "run-1", "EMPTY" => ""}
    scrubbed = WorkerEnvironment.scrub_inherited(env)

    assert Map.take(scrubbed, Map.keys(env)) == env
    assert map_size(scrubbed) == map_size(env) + length(@names)
  end

  test "an explicit entry for a secret name wins; the others stay unset" do
    scrubbed = WorkerEnvironment.scrub_inherited(%{"FOREMAN_API_SEAT_TOKEN" => "for-this-agent"})

    assert scrubbed["FOREMAN_API_SEAT_TOKEN"] == "for-this-agent"

    for name <- @names -- ["FOREMAN_API_SEAT_TOKEN"], do: assert(scrubbed[name] === false)
  end

  test "it is idempotent" do
    once = WorkerEnvironment.scrub_inherited(%{"A" => "b"})
    assert WorkerEnvironment.scrub_inherited(once) == once
  end

  test "the marker is `false`, so the stringifier a launch path may still hold would set the variable" do
    # The reason the scrub is applied AFTER `AgentRunner`'s `stringify_map/1`, not before.
    [{_name, marker}] = WorkerEnvironment.scrub_inherited(%{}) |> Enum.take(1)

    assert marker === false
    assert to_string(marker) == "false"
    assert to_string(nil) == ""
  end

  test "a non-map is a FunctionClauseError, not 'nothing to scrub'" do
    for bad <- [nil, [{"A", "b"}], "A=b", :env] do
      assert_raise FunctionClauseError, fn -> WorkerEnvironment.scrub_inherited(bad) end
    end
  end
end
