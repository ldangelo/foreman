defmodule ForemanServer.Workflow.RunExecutorStackPRTest do
  use ExUnit.Case, async: false

  alias ForemanServer.Workflow.RunExecutor
  alias ForemanServer.Workflow.StackPR

  setup do
    previous_create = Application.get_env(:foreman_server, :stack_pr_create_fun)
    previous_record = Application.get_env(:foreman_server, :stack_pr_record_fun)
    previous_clean = Application.get_env(:foreman_server, :worktree_clean_fun)

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn _payload -> :ok end)

    on_exit(fn ->
      restore_env(:stack_pr_create_fun, previous_create)
      restore_env(:stack_pr_record_fun, previous_record)
      restore_env(:worktree_clean_fun, previous_clean)
    end)

    :ok
  end

  test "first stacking phase targets the recorded run base branch" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      send(test_pid, {:stack_request, request})

      {:ok,
       %StackPR.Created{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/001-task-1",
         head_sha: "sha-1",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/1"
       }}
    end)

    assert {:ok, next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state(),
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert_receive {:stack_request, %StackPR.Request{} = request}
    assert request.base_branch == "main"
    assert request.phase_commit_result == :committed
    assert request.phase_id == "run-1-p001"
    assert next_state.stack_prs_created? == true
    assert next_state.stack_pr_ancestry.head_branch == "foreman/run-1-stack/001-task-1"
  end

  test "later stacking phase targets the prior stack head branch" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      send(test_pid, {:stack_request, request})

      {:ok,
       %StackPR.Created{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/002-task-1",
         head_sha: "sha-2",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/2"
       }}
    end)

    first = %{
      state()
      | stack_pr_ancestry: %StackPR.Ancestry{
          phase_id: "run-1-p001",
          head_branch: "foreman/run-1-stack/001-task-1",
          head_sha: "sha-1",
          pr_url: "https://github.com/acme/repo/pull/1"
        },
        stack_prs_created?: true
    }

    assert {:ok, next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               first,
               %{name: "verify", stack_pr: true},
               2,
               worktree_record(),
               :committed
             )

    assert_receive {:stack_request, %StackPR.Request{} = request}
    assert request.base_branch == "foreman/run-1-stack/001-task-1"
    assert next_state.stack_pr_ancestry.phase_id == "run-1-p002"
    assert next_state.stack_pr_ancestry.head_branch == "foreman/run-1-stack/002-task-1"
  end

  test "non-stacking phases leave stack ancestry unchanged and do not call StackPR" do
    Application.put_env(:foreman_server, :stack_pr_create_fun, fn _request ->
      flunk("StackPR must not run for absent or false stack_pr")
    end)

    prior = state_with_prior_stack()

    assert RunExecutor.__maybe_create_stack_pr_for_test__(
             prior,
             %{name: "middle"},
             2,
             worktree_record(),
             :committed
           ) == {:ok, prior}

    assert RunExecutor.__maybe_create_stack_pr_for_test__(
             prior,
             %{name: "middle", stack_pr: false},
             2,
             worktree_record(),
             :committed
           ) == {:ok, prior}
  end

  test "non-consecutive stack phases keep the most recent stack head as base" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      send(test_pid, {:stack_request, request})

      {:ok,
       %StackPR.Created{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/003-task-1",
         head_sha: "sha-3",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/3"
       }}
    end)

    {:ok, after_middle} =
      RunExecutor.__maybe_create_stack_pr_for_test__(
        state_with_prior_stack(),
        %{name: "middle", stack_pr: false},
        2,
        worktree_record(),
        :committed
      )

    assert {:ok, _next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               after_middle,
               %{name: "final", stack_pr: true},
               3,
               worktree_record(),
               :committed
             )

    assert_receive {:stack_request, %StackPR.Request{} = request}
    assert request.base_branch == "foreman/run-1-stack/001-task-1"
  end

  test "records created stack PR metadata before remembering ancestry" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:stack_record, payload})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      {:ok,
       %StackPR.Created{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/001-task-1",
         head_sha: "sha-1",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/1",
         pr_number: 1
       }}
    end)

    assert {:ok, _next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state(),
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert_receive {:stack_record, payload}
    assert payload.status == "created"
    assert payload.phase_id == "run-1-p001"
    assert payload.phase_index == 1
    assert payload.phase_name == "implement"
    assert payload.head_branch == "foreman/run-1-stack/001-task-1"
    assert payload.base_branch == "main"
    assert payload.pr_url == "https://github.com/acme/repo/pull/1"
  end

  test "records existing stack PR metadata and suppresses final AutoPR" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:stack_record, payload})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      {:ok,
       %StackPR.Existing{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/001-task-1",
         head_sha: "sha-1",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/1",
         pr_number: 1
       }}
    end)

    assert {:ok, next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state(),
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert next_state.stack_prs_created? == true
    assert RunExecutor.__final_auto_pr_skipped_by_stack_pr_for_test__(next_state)

    assert_receive {:stack_record, payload}
    assert payload.status == "existing"
    assert payload.pr_url == "https://github.com/acme/repo/pull/1"
    assert payload.phase_index == 1
  end

  test "records no-op stack metadata without suppressing final AutoPR" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:stack_record, payload})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      {:noop,
       %StackPR.Noop{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         reason: :nothing_to_commit
       }}
    end)

    assert {:ok, next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state(),
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :nothing_to_commit
             )

    assert next_state.stack_prs_created? == false
    assert next_state.stack_pr_ancestry == nil
    refute RunExecutor.__final_auto_pr_skipped_by_stack_pr_for_test__(next_state)

    assert_receive {:stack_record, payload}
    assert payload.status == "noop"
    assert payload.reason == "nothing_to_commit"
    assert payload.phase_index == 1
  end

  test "stack PR creation failure is recorded and fails the phase path" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:stack_record, payload})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      {:error,
       %StackPR.Failed{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         reason: :gh_pr_create_failed,
         exit_code: 1,
         output: "boom"
       }}
    end)

    assert {:error, {:stack_pr_failed, %StackPR.Failed{} = failure}} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state(),
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert failure.reason == :gh_pr_create_failed

    assert_receive {:stack_record, payload}
    assert payload.status == "failed"
    assert payload.reason == "gh_pr_create_failed"
    assert payload.phase_index == 1
  end

  test "final AutoPR is skipped only after a real stack PR exists" do
    refute RunExecutor.__final_auto_pr_skipped_by_stack_pr_for_test__(state())

    refute RunExecutor.__final_auto_pr_skipped_by_stack_pr_for_test__(%{
             state()
             | stack_prs_created?: false
           })

    assert RunExecutor.__final_auto_pr_skipped_by_stack_pr_for_test__(%{
             state()
             | stack_prs_created?: true
           })
  end

  test "successful stack PRs are recorded before destructive success cleanup runs" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:ordering, :record, payload.status, payload.head_branch})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      send(test_pid, {:ordering, :create})

      {:ok,
       %StackPR.Created{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         head_branch: "foreman/run-1-stack/001-task-1",
         head_sha: "sha-1",
         base_branch: request.base_branch,
         pr_url: "https://github.com/acme/repo/pull/1"
       }}
    end)

    Application.put_env(:foreman_server, :worktree_clean_fun, fn request ->
      send(test_pid, {:ordering, :cleanup, request.run_id})
      :ok
    end)

    assert {:ok, next_state} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state_with_destructive_cleanup(:always),
               %{name: "implement", command: "/skill:ensemble-full-implement-trd --foreman", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert :ok = RunExecutor.__cleanup_run_worktree_for_test__(next_state, :success)

    assert drain_ordering() == [
             {:create},
             {:record, "created", "foreman/run-1-stack/001-task-1"},
             {:cleanup, "run-1"}
           ]
  end

  test "failed stack PRs are recorded before destructive failure cleanup runs" do
    test_pid = self()

    Application.put_env(:foreman_server, :stack_pr_record_fun, fn payload ->
      send(test_pid, {:ordering, :record, payload.status, payload.reason})
      :ok
    end)

    Application.put_env(:foreman_server, :stack_pr_create_fun, fn %StackPR.Request{} = request ->
      {:error,
       %StackPR.Failed{
         phase_id: request.phase_id,
         phase_index: request.phase_index,
         reason: :gh_pr_create_failed,
         exit_code: 1,
         output: "boom"
       }}
    end)

    Application.put_env(:foreman_server, :worktree_clean_fun, fn request ->
      send(test_pid, {:ordering, :cleanup, request.run_id})
      :ok
    end)

    state = state_with_destructive_cleanup(:always)

    assert {:error, {:stack_pr_failed, %StackPR.Failed{reason: :gh_pr_create_failed}}} =
             RunExecutor.__maybe_create_stack_pr_for_test__(
               state,
               %{name: "implement", stack_pr: true},
               1,
               worktree_record(),
               :committed
             )

    assert :ok = RunExecutor.__cleanup_run_worktree_for_test__(state, :failure)

    assert drain_ordering() == [
             {:record, "failed", "gh_pr_create_failed"},
             {:cleanup, "run-1"}
           ]
  end

  test "Foreman stack ownership does not enable ensemble-owned stacked PRs" do
    env =
      RunExecutor.__foreman_env_for_test__(
        state(),
        Map.merge(worktree_record(), %{base_ref: "base-sha", implementation_key: "impl-key"}),
        "/tmp/foreman-artifact.md"
      )

    assert env["FOREMAN_ARTIFACT_PATH"] == "/tmp/foreman-artifact.md"
    assert env["FOREMAN_WORKTREE"] == "1"
    assert env["FOREMAN_EXPECTED_BRANCH"] == "foreman/run-1"
    refute Map.has_key?(env, "ENSEMBLE_USE_STACKED_PRS")
    refute Map.has_key?(env, "STACKED_PRS")
  end

  test "on_success cleanup does not run on stack PR failure paths" do
    test_pid = self()

    Application.put_env(:foreman_server, :worktree_clean_fun, fn _request ->
      send(test_pid, {:ordering, :cleanup})
      :ok
    end)

    assert :ok =
             RunExecutor.__cleanup_run_worktree_for_test__(
               state_with_destructive_cleanup(:on_success),
               :failure
             )

    assert drain_ordering() == []
  end

  defp restore_env(key, nil), do: Application.delete_env(:foreman_server, key)
  defp restore_env(key, value), do: Application.put_env(:foreman_server, key, value)

  defp state do
    %{
      run_id: "run-1",
      task: %{task_id: "task-1", project_id: "project-1", provider_tracked: false},
      source: :task,
      plan_context: nil,
      run_base_branch: {:ok, "main"},
      stack_pr_ancestry: nil,
      stack_prs_created?: false
    }
  end

  defp state_with_prior_stack do
    %{
      state()
      | stack_pr_ancestry: %StackPR.Ancestry{
          phase_id: "run-1-p001",
          head_branch: "foreman/run-1-stack/001-task-1",
          head_sha: "sha-1",
          pr_url: "https://github.com/acme/repo/pull/1"
        },
        stack_prs_created?: true
    }
  end

  defp state_with_destructive_cleanup(cleanup) do
    Map.merge(state(), %{
      phase_specs: [],
      completed: [],
      run_worktree: %{
        cleanup: cleanup,
        operation_id: "wt-run-1",
        project_id: "project-1",
        project_root: "/tmp/project-1"
      }
    })
  end

  defp drain_ordering, do: drain_ordering([])

  defp drain_ordering(acc) do
    receive do
      {:ordering, :create} -> drain_ordering([{:create} | acc])
      {:ordering, :record, status, value} -> drain_ordering([{:record, status, value} | acc])
      {:ordering, :cleanup, run_id} -> drain_ordering([{:cleanup, run_id} | acc])
      {:ordering, :cleanup} -> drain_ordering([{:cleanup} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp worktree_record do
    %{worktree_path: "/tmp/worktree", branch: "foreman/run-1"}
  end
end
