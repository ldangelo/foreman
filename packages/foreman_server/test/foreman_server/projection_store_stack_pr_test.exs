defmodule ForemanServer.ProjectionStoreStackPRTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint ForemanServerWeb.Endpoint

  alias ForemanServer.MCP.Tools
  alias ForemanServer.ProjectionStore

  @now 1_700_000_000_000

  setup do
    reset_projections()
    on_exit(&reset_projections/0)
    :ok
  end

  test "projects stack PR events onto run and phase projections ordered by phase" do
    assert :ok = ProjectionStore.apply_events(stack_events("run-stack"))

    run = ProjectionStore.run("run-stack")

    assert run.pr_url == nil
    assert Enum.map(run.stack_prs, & &1.phase_index) == [1, 2, 3]
    assert Enum.map(run.stack_prs, & &1.status) == ["created", "noop", "failed"]
    assert hd(run.stack_prs).pr_url == "https://github.com/acme/repo/pull/1"
    assert Enum.at(run.stack_prs, 1).reason == "nothing_to_commit"
    assert Enum.at(run.stack_prs, 2).reason == "gh_pr_create_failed"

    assert %{
             stack_pr: %{
               status: "created",
               phase_index: 1,
               base_branch: "main",
               head_branch: "foreman/run-stack-stack/001-task"
             }
           } = ProjectionStore.phase_projection("run-stack-p001")

    assert %{stack_pr: %{status: "failed", reason: "gh_pr_create_failed"}} =
             ProjectionStore.phase_projection("run-stack-p003")
  end

  test "projection rebuilt from the same events has identical stack state" do
    events = stack_events("run-rebuild")

    assert :ok = ProjectionStore.apply_events(events)
    first = ProjectionStore.run("run-rebuild").stack_prs

    reset_projections()

    assert :ok = ProjectionStore.apply_events(events)
    rebuilt = ProjectionStore.run("run-rebuild").stack_prs

    assert rebuilt == first
  end

  test "GET /api/runs and foreman_run_get surface stack PR metadata" do
    assert :ok = ProjectionStore.apply_events(stack_events("run-api"))

    run_json =
      build_conn()
      |> get("/api/runs/run-api")
      |> json_response(200)
      |> get_in(["run"])

    assert get_in(run_json, ["stack_prs", Access.at(0), "pr_url"]) ==
             "https://github.com/acme/repo/pull/1"

    assert get_in(run_json, ["stack_prs", Access.at(2), "reason"]) == "gh_pr_create_failed"
    assert Map.fetch!(run_json, "pr_url") == nil

    list_json =
      build_conn()
      |> get("/api/runs")
      |> json_response(200)
      |> Map.fetch!("runs")
      |> Enum.find(&(&1["run_id"] == "run-api"))

    assert get_in(list_json, ["stack_prs", Access.at(1), "status"]) == "noop"

    assert {:ok, %{stack_prs: [%{phase_index: 1} | _]}} =
             Tools.call_tool("foreman_run_get", %{run_id: "run-api"})
  end

  defp stack_events(run_id) do
    [
      %{
        event_type: "RunStarted",
        payload: %{
          run_id: run_id,
          task_id: "task-#{run_id}",
          project_id: "project-stack",
          workflow_snapshot: %{}
        }
      },
      phase_started(run_id, 1, "implement"),
      phase_started(run_id, 2, "verify"),
      phase_started(run_id, 3, "release"),
      stack_event(run_id, 3, "release", "failed", %{
        reason: "gh_pr_create_failed",
        base_branch: "foreman/#{run_id}-stack/001-task"
      }),
      stack_event(run_id, 1, "implement", "created", %{
        head_branch: "foreman/#{run_id}-stack/001-task",
        head_sha: "sha-1",
        base_branch: "main",
        pr_url: "https://github.com/acme/repo/pull/1",
        pr_number: 1
      }),
      stack_event(run_id, 2, "verify", "noop", %{
        reason: "nothing_to_commit",
        base_branch: "foreman/#{run_id}-stack/001-task",
        prior_phase_id: "#{run_id}-p001",
        prior_pr_url: "https://github.com/acme/repo/pull/1"
      })
    ]
  end

  defp phase_started(run_id, index, name) do
    %{
      event_type: "PhaseStarted",
      payload: %{
        run_id: run_id,
        phase_id: phase_id(run_id, index),
        index: index,
        name: name,
        attempt: 1,
        artifact_template: "phase-#{index}.md"
      }
    }
  end

  defp stack_event(run_id, index, name, status, attrs) do
    %{
      event_type: "PhaseStackPrRecorded",
      payload:
        Map.merge(
          %{
            run_id: run_id,
            phase_id: phase_id(run_id, index),
            phase_index: index,
            phase_name: name,
            status: status,
            recorded_at: @now + index
          },
          attrs
        )
    }
  end

  defp phase_id(run_id, index), do: "#{run_id}-p" <> String.pad_leading(to_string(index), 3, "0")

  defp reset_projections do
    :sys.replace_state(ProjectionStore, fn state ->
      %{
        projects: %{},
        runs: %{},
        tasks: %{},
        phases: %{},
        pr_associations: %{},
        run_logs: %{},
        scheduler_intents: %{},
        subscribers: Map.get(state, :subscribers, %{}),
        project_active_runs: %{},
        worktrees: %{},
        worktree_create_orphans: %{},
        run_slots: %{capacity: 0, holders: %{}, waiters: []},
        works: %{},
        inbox_threads: %{}
      }
    end)

    :ok
  end
end
