defmodule ForemanServer.Workflow.StackPRTest do
  use ExUnit.Case, async: false

  alias ForemanServer.Workflow.StackPR

  setup do
    repo = Path.join(System.tmp_dir!(), "stack-pr-#{System.unique_integer([:positive])}")
    File.rm_rf!(repo)
    File.mkdir_p!(repo)
    git!(repo, ["init", "--initial-branch=main", "--quiet"])
    git!(repo, ["config", "user.email", "t@example.com"])
    git!(repo, ["config", "user.name", "Test"])
    File.write!(Path.join(repo, "README.md"), "seed\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "--no-gpg-sign", "-m", "seed", "--quiet"])

    on_exit(fn -> File.rm_rf(repo) end)

    %{repo: repo}
  end

  test "pushes the phase stack branch before creating a PR", %{repo: repo} do
    checkout_run_branch!(repo)
    write_commit!(repo, "phase.txt", "phase work\n")

    runner =
      runner(fn
        "git", ["push", "-u", "origin", _branch], _opts -> {"", 0}
        "gh", ["pr", "view" | _], _opts -> {"no pull requests found", 1}
        "gh", ["pr", "create" | _], _opts -> {"https://github.com/acme/repo/pull/12\n", 0}
        executable, args, opts -> System.cmd(executable, args, opts)
      end)

    assert {:ok, %StackPR.Created{} = result} = StackPR.create(request(repo, runner))

    assert result.base_branch == "main"
    assert result.head_branch == "foreman/run-1-stack/001-task-1"
    assert result.pr_url == "https://github.com/acme/repo/pull/12"
    assert result.pr_number == 12
    assert rev_parse!(repo, result.head_branch) == result.head_sha

    assert commands() == [
             {"git", ["rev-parse", "--verify", "HEAD"]},
             {"git", ["branch", "-f", "foreman/run-1-stack/001-task-1", result.head_sha]},
             {"git", ["rev-list", "--count", "main..foreman/run-1-stack/001-task-1"]},
             {"git", ["push", "-u", "origin", "foreman/run-1-stack/001-task-1"]},
             {"gh",
              ["pr", "view", "--head", "foreman/run-1-stack/001-task-1", "--json", "url,number"]},
             {"gh",
              [
                "pr",
                "create",
                "--base",
                "main",
                "--head",
                "foreman/run-1-stack/001-task-1",
                "--title",
                "feat(implement): phase 1 stack",
                "--body",
                "Foreman run `run-1` phase 1 stack PR."
              ]}
           ]
  end

  test "pushed stack branch survives after the local worktree is removed", %{repo: repo} do
    remote = Path.join(System.tmp_dir!(), "stack-pr-remote-#{System.unique_integer([:positive])}.git")
    File.rm_rf!(remote)
    git!(File.cwd!(), ["init", "--bare", remote, "--quiet"])
    on_exit(fn -> File.rm_rf(remote) end)

    git!(repo, ["remote", "add", "origin", remote])
    git!(repo, ["push", "-u", "origin", "main", "--quiet"])
    checkout_run_branch!(repo)
    write_commit!(repo, "phase.txt", "phase work\n")

    runner =
      runner(fn
        "gh", ["pr", "view" | _], _opts -> {"no pull requests found", 1}
        "gh", ["pr", "create" | _], _opts -> {"https://github.com/acme/repo/pull/12\n", 0}
        executable, args, opts -> System.cmd(executable, args, opts)
      end)

    assert {:ok, %StackPR.Created{} = result} = StackPR.create(request(repo, runner))

    File.rm_rf!(repo)

    assert {remote_sha, 0} =
             System.cmd("git", ["--git-dir", remote, "rev-parse", result.head_branch],
               stderr_to_stdout: true
             )

    assert String.trim(remote_sha) == result.head_sha
  end

  test "does not push or invoke gh when the phase produced no new commit", %{repo: repo} do
    runner = runner(fn executable, args, opts -> System.cmd(executable, args, opts) end)

    assert {:noop, %StackPR.Noop{} = noop} =
             StackPR.create(request(repo, runner, phase_commit_result: :nothing_to_commit))

    assert noop.reason == :nothing_to_commit
    assert commands() == []
  end

  test "does not invoke gh pr create when the stack branch has no commits beyond base", %{
    repo: repo
  } do
    checkout_run_branch!(repo)

    runner =
      runner(fn
        "git", ["push", "-u", "origin", _branch], _opts ->
          flunk("push must not run for an empty stack")

        "gh", ["pr", "create" | _], _opts ->
          flunk("gh pr create must not run for an empty stack")

        executable, args, opts ->
          System.cmd(executable, args, opts)
      end)

    assert {:noop, %StackPR.Noop{} = noop} = StackPR.create(request(repo, runner))
    assert noop.reason == :no_commits_ahead

    refute Enum.any?(commands(), fn {exe, args} ->
             exe == "gh" and Enum.take(args, 2) == ["pr", "create"]
           end)

    refute Enum.any?(commands(), fn {exe, args} ->
             exe == "git" and Enum.take(args, 1) == ["push"]
           end)
  end

  test "returns an existing PR when gh can discover one", %{repo: repo} do
    checkout_run_branch!(repo)
    write_commit!(repo, "phase.txt", "phase work\n")

    runner =
      runner(fn
        "git", ["push", "-u", "origin", _branch], _opts ->
          {"", 0}

        "gh", ["pr", "view" | _], _opts ->
          {~s({"url":"https://github.com/acme/repo/pull/44","number":44}), 0}

        "gh", ["pr", "create" | _], _opts ->
          flunk("existing PR must prevent duplicate creation")

        executable, args, opts ->
          System.cmd(executable, args, opts)
      end)

    assert {:ok, %StackPR.Existing{} = result} = StackPR.create(request(repo, runner))
    assert result.pr_url == "https://github.com/acme/repo/pull/44"
    assert result.pr_number == 44

    refute Enum.any?(commands(), fn {exe, args} ->
             exe == "gh" and Enum.take(args, 2) == ["pr", "create"]
           end)
  end

  test "gh pr create failure includes exit code and output", %{repo: repo} do
    checkout_run_branch!(repo)
    write_commit!(repo, "phase.txt", "phase work\n")

    runner =
      runner(fn
        "git", ["push", "-u", "origin", _branch], _opts -> {"", 0}
        "gh", ["pr", "view" | _], _opts -> {"not found", 1}
        "gh", ["pr", "create" | _], _opts -> {"boom", 7}
        executable, args, opts -> System.cmd(executable, args, opts)
      end)

    assert {:error, %StackPR.Failed{} = failure} = StackPR.create(request(repo, runner))
    assert failure.reason == :gh_pr_create_failed
    assert failure.exit_code == 7
    assert failure.output == "boom"
  end

  test "unexpected command result is an explicit failure", %{repo: repo} do
    runner = runner(fn "git", ["rev-parse", "--verify", "HEAD"], _opts -> :wat end)

    assert {:error, %StackPR.Failed{} = failure} = StackPR.create(request(repo, runner))
    assert failure.reason == {:unexpected_command_result, :wat}
  end

  defp request(repo, runner, opts \\ []) do
    %StackPR.Request{
      run_id: "run-1",
      phase_id: "run-1-p001",
      phase_index: 1,
      phase_name: "implement",
      task_id: "task-1",
      worktree_path: repo,
      run_branch: "foreman/run-1",
      base_branch: "main",
      phase_commit_result: Keyword.get(opts, :phase_commit_result, :committed),
      command_runner: runner
    }
  end

  defp runner(fun) do
    test_pid = self()

    fn executable, args, opts ->
      send(test_pid, {:stack_pr_command, executable, args})
      fun.(executable, args, opts)
    end
  end

  defp commands, do: drain_commands([])

  defp drain_commands(acc) do
    receive do
      {:stack_pr_command, executable, args} -> drain_commands([{executable, args} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp checkout_run_branch!(repo), do: git!(repo, ["checkout", "-b", "foreman/run-1", "--quiet"])

  defp write_commit!(repo, relative, body) do
    path = Path.join(repo, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    git!(repo, ["add", "."])
    git!(repo, ["commit", "--no-gpg-sign", "-m", "phase", "--quiet"])
  end

  defp rev_parse!(repo, ref) do
    git!(repo, ["rev-parse", "--verify", ref]) |> String.trim()
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    output
  end
end
