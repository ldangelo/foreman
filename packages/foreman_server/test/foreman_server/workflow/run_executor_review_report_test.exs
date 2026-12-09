defmodule ForemanServer.Workflow.RunExecutorReviewReportTest do
  @moduledoc """
  `RunExecutor.phase_finish/5` fails a review phase (report named `REVIEW_*.md`) whose report is
  missing, empty or whitespace-only with `{:review_artifact_empty | :review_artifact_missing, path}`, one that exists but cannot be read with `{:review_artifact_unreadable, path, reason}`,
  and one whose findings or risk-judgement block is malformed, or whose report is over the size
  bound, with `{:review_findings_malformed | :review_risk_judgement_malformed, path, reason}`.
  It records no `PhaseCompleted`. A report with no block at all is not an error here. The declared
  artifact of every OTHER agent (`:prompt`) phase must exist and hold something, or the phase fails
  with `{:phase_artifact_missing | :phase_artifact_empty, path}` / `{:phase_artifact_unreadable, path, reason}`
  (foreman-n0td6), and a phase on a bundled prompt must carry that prompt's mandated sections or fails with
  `{:phase_artifact_malformed, path, {:missing_sections, names}}` (foreman-oilgv); a `command:` or `bash:` phase may print nothing.
  """
  use ExUnit.Case, async: false

  alias ForemanServer.{CommandRouter, ProjectionStore}
  alias ForemanServer.TestSupport.{ProjectionStoreReset, RunSlotsReset, UniqueIds}
  alias ForemanServer.Workflow.{PhaseSpec, RunExecutor}

  @moduletag :tmp_dir

  @content "# Implementation report\n\nwritten in a worktree that is reclaimed later ✓\n"

  setup %{tmp_dir: dir} do
    :ok = ForemanServer.DispatcherQuiesce.suspend!()
    RunSlotsReset.reset!()
    on_exit(&ProjectionStoreReset.reset!/0)

    previous = System.get_env("HOME")
    System.put_env("HOME", Path.join(dir, "home"))

    on_exit(fn ->
      if previous == nil, do: System.delete_env("HOME"), else: System.put_env("HOME", previous)
    end)

    run_id = UniqueIds.unique_run_id("review-report")
    project_id = "project-#{run_id}"
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)

    {:ok, _} =
      CommandRouter.dispatch(%{
        type: "project.register",
        payload: %{project_id: project_id, path: repo},
        aggregate_id: "project:#{project_id}"
      })

    assert {:ok, started} =
             ForemanServer.RunAdmission.start(project_id, %{
               run_id: run_id,
               task_id: "task-#{run_id}",
               workflow_snapshot: %{phases: []},
               phase_specs: []
             })

    refute started in [:queued, :slot_queued]

    spec = %{name: "first"}

    state = %{
      run_id: run_id,
      task: %{task_id: "task-#{run_id}", project_id: project_id},
      resuming?: false,
      resume_from: 0,
      phase_specs: [spec, %{name: "second"}],
      current_phase: nil,
      status: :ready,
      completed: [],
      phase_statuses: %{},
      worktree_spec: %{enabled: false},
      plan_context: nil,
      artifact_base: RunExecutor.artifact_base()
    }

    # The report of phase 1, where a `{task.projectReportsDir}` template puts it: in the worktree.
    report = Path.join([dir, "worktree", "docs", "reports", "REVIEW_REPORT.md"])
    File.mkdir_p!(Path.dirname(report))
    File.write!(report, @content)

    assert {:ok, state, record} = RunExecutor.phase_begin(state, spec, 0)

    %{run_id: run_id, state: state, spec: spec, record: record, report: report, dir: dir}
  end

  test "an empty review report fails the phase", ctx do
    %{run_id: run_id, state: state, spec: spec, record: record, report: report} = ctx
    File.write!(report, "")

    assert {:error, {:review_artifact_empty, ^report}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)

    refute Enum.any?(ProjectionStore.phases_for_run(run_id), &(&1.status == "completed"))
  end

  test "a whitespace-only review report fails the phase", ctx do
    %{state: state, spec: spec, record: record, report: report} = ctx
    File.write!(report, " \n\t\n")

    assert {:error, {:review_artifact_empty, ^report}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  test "a missing review report fails the phase", ctx do
    %{state: state, spec: spec, record: record, report: report} = ctx
    File.rm!(report)

    assert {:error, {:review_artifact_missing, ^report}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  test "a non-empty review report completes the phase", ctx do
    %{state: state, spec: spec, record: record, report: report} = ctx
    File.write!(report, "# Review\nok\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  # foreman-n0td6: a plan phase whose pi turn errored left an empty PLAN.md, the phase completed, and the fix phase
  # then ran on nothing. The DECLARED artifact of every agent phase is checked, not only REVIEW*. The phase specs
  # below go through `PhaseSpec.normalize/1` as production does, which is where `:action` and `:artifact_template`
  # come from.
  defp agent_spec,
    do:
      PhaseSpec.normalize(%{
        "name" => "first",
        "prompt" => "plan.md",
        "artifact" => "{task.projectReportsDir}/PLAN.md"
      })

  test "an agent phase whose artifact is empty fails the phase and records no PhaseCompleted",
       ctx do
    %{run_id: run_id, state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "")

    assert {:error, {:phase_artifact_empty, ^plan}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)

    refute Enum.any?(ProjectionStore.phases_for_run(run_id), &(&1.status == "completed"))
  end

  test "an agent phase whose artifact is whitespace-only fails the phase", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "\n\n")

    assert {:error, {:phase_artifact_empty, ^plan}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)
  end

  test "an agent phase whose artifact is missing fails the phase", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")

    assert {:error, {:phase_artifact_missing, ^plan}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)
  end

  test "an agent phase whose artifact exists but cannot be read is unreadable, not missing",
       ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.mkdir_p!(plan)

    assert {:error, {:phase_artifact_unreadable, ^plan, :not_regular}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)
  end

  test "an agent phase with a non-empty artifact completes", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "# Plan\n\n1. do it\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)
  end

  test "an agent phase's artifact over the read bound is not empty and completes", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, String.duplicate("x", 4 * 1024 * 1024 + 1))

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, plan)
  end

  test "an agent phase that declares no artifact is not checked (its default path holds the agent's final text)",
       ctx do
    %{state: state, record: record, dir: dir} = ctx
    default_path = Path.join(dir, "phase-1.md")
    File.write!(default_path, "")
    undeclared = PhaseSpec.normalize(%{"name" => "first", "prompt" => "plan.md"})

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, undeclared, 0, record, default_path)
  end

  test "an agent phase whose artifact is declared as a map with a path is checked too", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "")

    mapped =
      PhaseSpec.normalize(%{
        "name" => "first",
        "prompt" => "plan.md",
        "artifact" => %{"path" => "{task.projectReportsDir}/PLAN.md"}
      })

    assert {:error, {:phase_artifact_empty, ^plan}} =
             RunExecutor.phase_finish(state, mapped, 0, record, plan)
  end

  # foreman-oilgv: a bundled prompt's artifact must carry every section that prompt mandates.
  @fixtures Path.expand("../../fixtures/artifact_structure", __DIR__)
  @fragment ~s({"path":"packages/foreman_cli/cmd/foreman/task.go","line_start":100,"line_end":250})

  defp bundled_spec(prompt, artifact),
    do:
      PhaseSpec.normalize(%{
        "name" => "first",
        "prompt" => prompt,
        "artifact" => "{task.projectReportsDir}/#{artifact}"
      })

  defp sections_body(names),
    do: Enum.map_join(names, "\n\n", &"## #{&1}\n\nUnknown: nothing recorded.")

  @plan_sections [
    "Verdict",
    "Root cause",
    "Failing check first",
    "Edits",
    "Verification",
    "Out of scope"
  ]
  @fix_sections [
    "Root cause",
    "Change",
    "Deviations from the plan",
    "Tests",
    "Local verification",
    "Follow-ups"
  ]

  test "the 83-byte JSON fragment as PLAN.md fails the plan phase as malformed", ctx do
    %{state: state, record: record, dir: dir, run_id: run_id} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, @fragment)
    assert byte_size(@fragment) == 83

    assert {:error, {:phase_artifact_malformed, ^plan, {:missing_sections, missing}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )

    assert missing == @plan_sections
    refute Enum.any?(ProjectionStore.phases_for_run(run_id), &(&1.status == "completed"))
  end

  test "a long junk PLAN.md with no sections fails (size is not the check)", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, String.duplicate(@fragment <> "\n", 200))
    assert File.stat!(plan).size > 10_000

    assert {:error, {:phase_artifact_malformed, ^plan, {:missing_sections, _}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  test "a real six-section PLAN.md passes", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.cp!(Path.join(@fixtures, "PLAN.md"), plan)

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  test "a PLAN.md with only three of the six sections fails", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, sections_body(Enum.take(@plan_sections, 3)))

    assert {:error,
            {:phase_artifact_malformed, ^plan,
             {:missing_sections, ["Edits", "Verification", "Out of scope"]}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  test "the prompt-sanctioned Blocked plan passes", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "Blocked: no issue description supplied\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  for {label, body} <- [
        {"emphasised", "**Blocked**: no issue description supplied"},
        {"blockquoted", "> Blocked: no issue description supplied"},
        {"heading", "## Blocked: no issue description supplied"},
        {"list item", "- **BLOCKED:** no issue description supplied"},
        {"lowercase", "blocked: no issue description supplied\n"}
      ] do
    test "a #{label} Blocked plan passes", ctx do
      %{state: state, record: record, dir: dir} = ctx
      plan = Path.join(dir, "PLAN.md")
      File.write!(plan, unquote(body))

      assert {:ok, %{phase_statuses: %{1 => :completed}}} =
               RunExecutor.phase_finish(
                 state,
                 bundled_spec("fix-plan.md", "PLAN.md"),
                 0,
                 record,
                 plan
               )
    end
  end

  test "a multi-line plan that opens with Blocked: still fails", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, "Blocked: no issue description supplied\n\nand then some more text\n")

    assert {:error, {:phase_artifact_malformed, ^plan, {:missing_sections, _}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  test "a real FIX_REPORT.md passes and a junk one fails", ctx do
    %{state: state, record: record, dir: dir} = ctx
    report = Path.join(dir, "FIX_REPORT.md")
    spec = bundled_spec("fix.md", "FIX_REPORT.md")
    File.cp!(Path.join(@fixtures, "FIX_REPORT.md"), report)

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)

    File.write!(report, String.duplicate("x = 1;\n", 2_000))

    assert {:error, {:phase_artifact_malformed, ^report, {:missing_sections, @fix_sections}}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  test "a FIX_REPORT.md whose sections all say Unknown passes", ctx do
    %{state: state, record: record, dir: dir} = ctx
    report = Path.join(dir, "FIX_REPORT.md")
    File.write!(report, sections_body(@fix_sections))

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("fix.md", "FIX_REPORT.md"),
               0,
               record,
               report
             )
  end

  test "a custom prompt with junk in PLAN.md gets the presence check only", ctx do
    %{state: state, record: record, dir: dir} = ctx
    plan = Path.join(dir, "PLAN.md")
    File.write!(plan, @fragment)

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(
               state,
               bundled_spec("my-plan.md", "PLAN.md"),
               0,
               record,
               plan
             )
  end

  test "a command or bash phase may leave its artifact empty", ctx do
    %{state: state, record: record, dir: dir} = ctx
    empty = Path.join(dir, "OUTPUT.txt")
    File.write!(empty, "")

    command =
      PhaseSpec.normalize(%{
        "name" => "first",
        "command" => "true",
        "artifact" => "{task.projectReportsDir}/OUT.txt"
      })

    bash =
      PhaseSpec.normalize(%{
        "name" => "first",
        "bash" => "true",
        "artifact" => "{task.projectReportsDir}/OUT.txt"
      })

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, command, 0, record, empty)

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, bash, 0, record, empty)
  end

  test "an agent phase's REVIEW report keeps the review reasons, not the phase ones", ctx do
    %{state: state, record: record, report: report} = ctx
    File.write!(report, "")

    assert {:error, {:review_artifact_empty, ^report}} =
             RunExecutor.phase_finish(state, agent_spec(), 0, record, report)
  end

  # The blocks a review report carries, each marker alone on its own line.
  @findings_start "<!-- FOREMAN_REVIEW_FINDINGS_START -->"
  @findings_end "<!-- FOREMAN_REVIEW_FINDINGS_END -->"
  @findings_json ~s({"schema": "foreman.review_findings/1", "reviewed": true, "findings": []})
  @risk_start "<!-- FOREMAN_RISK_JUDGEMENT_START -->"
  @risk_end "<!-- FOREMAN_RISK_JUDGEMENT_END -->"
  @risk_json ~s({"schema": "foreman.risk_judgement/1", "level": "LOW", "rationale": "docs only"})

  defp findings_block, do: Enum.join([@findings_start, @findings_json, @findings_end], "\n")
  defp risk_block, do: Enum.join([@risk_start, @risk_json, @risk_end], "\n")

  test "a review report with both blocks well formed completes the phase", ctx do
    %{state: state, spec: spec, record: record, report: report} = ctx
    File.write!(report, "# Review\n\n" <> findings_block() <> "\n\n" <> risk_block() <> "\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  test "a findings marker followed by its JSON on one line fails the phase", ctx do
    %{run_id: run_id, state: state, spec: spec, record: record, report: report} = ctx

    File.write!(
      report,
      "# Review\n\n" <> @findings_start <> " " <> @findings_json <> "\n" <> @findings_end <> "\n"
    )

    assert {:error, {:review_findings_malformed, ^report, _reason}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)

    refute Enum.any?(ProjectionStore.phases_for_run(run_id), &(&1.status == "completed"))
  end

  test "a malformed risk judgement fails the phase even when the findings are fine", ctx do
    %{run_id: run_id, state: state, spec: spec, record: record, report: report} = ctx

    File.write!(
      report,
      "# Review\n\n" <>
        findings_block() <>
        "\n\n" <> @risk_start <> " " <> @risk_json <> "\n" <> @risk_end <> "\n"
    )

    assert {:error, {:review_risk_judgement_malformed, ^report, defect}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)

    assert is_binary(defect)
    refute Enum.any?(ProjectionStore.phases_for_run(run_id), &(&1.status == "completed"))
  end

  test "a review report over the size bound fails the phase", ctx do
    %{state: state, spec: spec, record: record, report: report} = ctx
    File.write!(report, String.duplicate("x", 4 * 1024 * 1024 + 1))

    assert {:error, {:review_findings_malformed, ^report, :too_large}} =
             RunExecutor.phase_finish(state, spec, 0, record, report)
  end

  test "a review report that exists but cannot be read is unreadable, not missing", ctx do
    %{state: state, spec: spec, record: record, dir: dir} = ctx
    # A directory named like a report: present, never a readable report.
    unreadable = Path.join(dir, "REVIEW_REPORT_DIR.md")
    File.mkdir_p!(unreadable)

    assert {:error, {:review_artifact_unreadable, ^unreadable, :not_regular}} =
             RunExecutor.phase_finish(state, spec, 0, record, unreadable)
  end

  test "a review report with no block at all is not an error here", ctx do
    %{state: state, spec: spec, record: record, dir: dir} = ctx
    # The CodeRabbit review writes no block when its engine could not run.
    coderabbit = Path.join(dir, "REVIEW_CODERABBIT_REPORT.md")
    File.write!(coderabbit, "# Review\nThe review engine did not run.\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, spec, 0, record, coderabbit)
  end

  test "a non-review artifact with a malformed block is not inspected", ctx do
    %{state: state, spec: spec, record: record, dir: dir} = ctx
    other = Path.join(dir, "PLAN.md")
    File.write!(other, @findings_start <> " " <> @findings_json <> "\n")

    assert {:ok, %{phase_statuses: %{1 => :completed}}} =
             RunExecutor.phase_finish(state, spec, 0, record, other)
  end
end
