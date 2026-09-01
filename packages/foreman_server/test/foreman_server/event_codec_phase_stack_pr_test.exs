defmodule ForemanServer.EventCodecPhaseStackPrTest do
  use ExUnit.Case, async: true

  alias ForemanServer.EventCodec
  alias ForemanServer.Events.PhaseStackPrRecorded

  test "created stack PR event survives encode/decode with branches and ancestry" do
    event =
      EventCodec.decode!("PhaseStackPrRecorded", %{
        "run_id" => "run-1",
        "phase_id" => "run-1-p002",
        "phase_index" => 2,
        "phase_name" => "verify",
        "status" => "created",
        "head_branch" => "foreman/run-1-stack/002-task",
        "head_sha" => "abc123",
        "base_branch" => "foreman/run-1-stack/001-task",
        "pr_url" => "https://github.com/acme/repo/pull/2",
        "pr_number" => 2,
        "prior_phase_id" => "run-1-p001",
        "prior_pr_url" => "https://github.com/acme/repo/pull/1",
        "recorded_at" => 1_700_000_000_000
      })

    assert %PhaseStackPrRecorded{} = event
    assert event.phase_index == 2
    assert event.base_branch == "foreman/run-1-stack/001-task"
    assert event.pr_url == "https://github.com/acme/repo/pull/2"
    assert event.prior_phase_id == "run-1-p001"
    assert event.prior_pr_url == "https://github.com/acme/repo/pull/1"
  end

  test "noop stack PR event preserves skip reason" do
    assert %PhaseStackPrRecorded{status: "noop", reason: "nothing_to_commit"} =
             EventCodec.decode!("PhaseStackPrRecorded", %{
               run_id: "run-1",
               phase_id: "run-1-p001",
               phase_index: 1,
               phase_name: "implement",
               status: "noop",
               reason: "nothing_to_commit",
               recorded_at: 1_700_000_000_001
             })
  end

  test "failed stack PR event preserves failure reason" do
    assert %PhaseStackPrRecorded{status: "failed", reason: "gh_pr_create_failed"} =
             EventCodec.decode!("PhaseStackPrRecorded", %{
               run_id: "run-1",
               phase_id: "run-1-p001",
               phase_index: 1,
               phase_name: "implement",
               status: "failed",
               reason: "gh_pr_create_failed",
               base_branch: "main",
               recorded_at: 1_700_000_000_002
             })
  end

  test "typed stack PR event rejects unknown payload fields" do
    assert_raise ArgumentError, ~r/unknown fields/, fn ->
      EventCodec.decode!("PhaseStackPrRecorded", %{
        run_id: "run-1",
        phase_id: "run-1-p001",
        phase_index: 1,
        phase_name: "implement",
        status: "noop",
        reason: "nothing_to_commit",
        recorded_at: 1_700_000_000_001,
        surprise: "nope"
      })
    end
  end
end
