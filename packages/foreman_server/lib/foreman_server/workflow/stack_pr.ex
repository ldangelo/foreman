defmodule ForemanServer.Workflow.StackPR do
  @moduledoc """
  Creates one GitHub PR for a workflow phase's `stack_pr: true` checkpoint.

  The run still executes on one Foreman-owned branch. This module snapshots the
  current run-branch HEAD into a derived phase stack branch, pushes that branch,
  and opens or discovers the GitHub PR for that layer.

  Stack branch names use `foreman/<run_id>-stack/<phase>-<token>`, not
  `foreman/<run_id>/stack/...`: the default run branch is `foreman/<run_id>`,
  and Git cannot store both that ref and child refs beneath it.
  """

  require Logger

  defmodule Request do
    @moduledoc "Typed request for phase stack PR creation."
    @enforce_keys [
      :run_id,
      :phase_id,
      :phase_index,
      :phase_name,
      :worktree_path,
      :run_branch,
      :base_branch,
      :phase_commit_result
    ]
    defstruct [
      :run_id,
      :phase_id,
      :phase_index,
      :phase_name,
      :task_id,
      :worktree_path,
      :run_branch,
      :base_branch,
      :phase_commit_result,
      :prior_stack,
      :command_runner
    ]
  end

  defmodule Ancestry do
    @moduledoc "In-memory pointer to the previous successful stack layer."
    @enforce_keys [:phase_id, :head_branch, :head_sha, :pr_url]
    defstruct [:phase_id, :head_branch, :head_sha, :pr_url]
  end

  defmodule Created do
    @moduledoc "A new phase stack PR was created."
    @enforce_keys [:phase_id, :phase_index, :head_branch, :head_sha, :base_branch, :pr_url]
    defstruct [
      :phase_id,
      :phase_index,
      :head_branch,
      :head_sha,
      :base_branch,
      :pr_url,
      :pr_number
    ]
  end

  defmodule Existing do
    @moduledoc "A PR already existed for the phase stack branch."
    @enforce_keys [:phase_id, :phase_index, :head_branch, :head_sha, :base_branch, :pr_url]
    defstruct [
      :phase_id,
      :phase_index,
      :head_branch,
      :head_sha,
      :base_branch,
      :pr_url,
      :pr_number
    ]
  end

  defmodule Noop do
    @moduledoc "No PR was opened because the phase produced no PR-worthy diff."
    @enforce_keys [:phase_id, :phase_index, :reason]
    defstruct [:phase_id, :phase_index, :reason, :head_branch, :head_sha, :base_branch]
  end

  defmodule Failed do
    @moduledoc "Stack PR creation failed."
    @enforce_keys [:phase_id, :phase_index, :reason]
    defstruct [
      :phase_id,
      :phase_index,
      :reason,
      :head_branch,
      :head_sha,
      :base_branch,
      :exit_code,
      :output
    ]
  end

  @type request :: %Request{}
  @type ancestry :: %Ancestry{}
  @type result :: {:ok, %Created{} | %Existing{}} | {:noop, %Noop{}} | {:error, %Failed{}}

  @doc "Create or discover the phase stack PR described by `request`."
  @spec create(request()) :: result()
  def create(%Request{} = request) do
    with :ok <- validate_request(request),
         :ok <- validate_phase_commit_result(request),
         {:ok, head_sha} <- current_head(request),
         head_branch = stack_branch(request),
         :ok <- create_or_update_branch(request, head_branch, head_sha),
         {:ok, ahead} <- commits_ahead(request, head_branch) do
      if ahead == 0 do
        {:noop,
         %Noop{
           phase_id: request.phase_id,
           phase_index: request.phase_index,
           reason: :no_commits_ahead,
           head_branch: head_branch,
           head_sha: head_sha,
           base_branch: request.base_branch
         }}
      else
        push_and_open(request, head_branch, head_sha)
      end
    else
      {:noop, %Noop{}} = noop -> noop
      {:error, %Failed{}} = err -> err
      {:error, reason} -> {:error, failed(request, reason)}
    end
  end

  def create(other),
    do: {:error, %Failed{phase_id: nil, phase_index: nil, reason: {:invalid_request, other}}}

  defp validate_request(%Request{} = request) do
    cond do
      blank?(request.run_id) ->
        {:error, :invalid_run_id}

      blank?(request.phase_id) ->
        {:error, :invalid_phase_id}

      not is_integer(request.phase_index) or request.phase_index < 1 ->
        {:error, :invalid_phase_index}

      blank?(request.worktree_path) ->
        {:error, :invalid_worktree_path}

      blank?(request.run_branch) ->
        {:error, :invalid_run_branch}

      blank?(request.base_branch) ->
        {:error, :invalid_base_branch}

      true ->
        :ok
    end
  end

  defp validate_phase_commit_result(%Request{phase_commit_result: :committed}), do: :ok

  defp validate_phase_commit_result(%Request{} = request)
       when request.phase_commit_result in [:nothing_to_commit, :no_worktree, :commit_deferred] do
    {:noop,
     %Noop{
       phase_id: request.phase_id,
       phase_index: request.phase_index,
       reason: request.phase_commit_result,
       base_branch: request.base_branch
     }}
  end

  defp validate_phase_commit_result(%Request{phase_commit_result: other}),
    do: {:error, {:unexpected_phase_commit_result, other}}

  defp push_and_open(request, head_branch, head_sha) do
    with :ok <- push_branch(request, head_branch),
         :not_found <- existing_pr(request, head_branch, head_sha) do
      open_pr(request, head_branch, head_sha)
    else
      {:ok, %Existing{}} = ok -> ok
      {:error, %Failed{}} = err -> err
    end
  end

  defp current_head(request) do
    case run(request, "git", ["rev-parse", "--verify", "HEAD"]) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, exit_code} -> {:error, failed(request, :git_head_failed, exit_code, output)}
      other -> {:error, failed(request, {:unexpected_command_result, other})}
    end
  end

  defp create_or_update_branch(request, head_branch, head_sha) do
    case run(request, "git", ["branch", "-f", head_branch, head_sha]) do
      {_output, 0} ->
        :ok

      {output, exit_code} ->
        {:error, failed(request, :git_branch_failed, exit_code, output, head_branch, head_sha)}

      other ->
        {:error,
         failed(request, {:unexpected_command_result, other}, nil, nil, head_branch, head_sha)}
    end
  end

  defp commits_ahead(request, head_branch) do
    case run(request, "git", ["rev-list", "--count", request.base_branch <> ".." <> head_branch]) do
      {output, 0} ->
        case Integer.parse(String.trim(output)) do
          {count, _} ->
            {:ok, count}

          :error ->
            {:error, failed(request, {:unparsable_rev_list, output}, nil, nil, head_branch)}
        end

      {output, exit_code} ->
        {:error, failed(request, :git_rev_list_failed, exit_code, output, head_branch)}

      other ->
        {:error, failed(request, {:unexpected_command_result, other}, nil, nil, head_branch)}
    end
  end

  defp push_branch(request, head_branch) do
    Logger.info("StackPR.run_id=#{request.run_id} git push -u origin #{head_branch}")

    case run(request, "git", ["push", "-u", "origin", head_branch]) do
      {_output, 0} ->
        :ok

      {output, exit_code} ->
        {:error, failed(request, :git_push_failed, exit_code, output, head_branch)}

      other ->
        {:error, failed(request, {:unexpected_command_result, other}, nil, nil, head_branch)}
    end
  end

  defp existing_pr(request, head_branch, head_sha) do
    case run(request, "gh", ["pr", "view", "--head", head_branch, "--json", "url,number"]) do
      {output, 0} ->
        case parse_pr_json(output) do
          {:ok, pr_url, pr_number} ->
            {:ok,
             %Existing{
               phase_id: request.phase_id,
               phase_index: request.phase_index,
               head_branch: head_branch,
               head_sha: head_sha,
               base_branch: request.base_branch,
               pr_url: pr_url,
               pr_number: pr_number
             }}

          {:error, reason} ->
            {:error, failed(request, reason, nil, output, head_branch)}
        end

      {_output, _exit_code} ->
        :not_found

      other ->
        {:error, failed(request, {:unexpected_command_result, other}, nil, nil, head_branch)}
    end
  end

  defp open_pr(request, head_branch, head_sha) do
    title =
      "feat(#{safe_token(request.phase_name || request.phase_id)}): phase #{request.phase_index} stack"

    body = "Foreman run `#{request.run_id}` phase #{request.phase_index} stack PR."

    args = [
      "pr",
      "create",
      "--base",
      request.base_branch,
      "--head",
      head_branch,
      "--title",
      title,
      "--body",
      body
    ]

    Logger.info(
      "StackPR.run_id=#{request.run_id} gh pr create --base=#{request.base_branch} --head=#{head_branch}"
    )

    case run(request, "gh", args) do
      {output, 0} ->
        pr_url = pr_url_from_output(output) || String.trim(output)

        {:ok,
         %Created{
           phase_id: request.phase_id,
           phase_index: request.phase_index,
           head_branch: head_branch,
           head_sha: head_sha,
           base_branch: request.base_branch,
           pr_url: pr_url,
           pr_number: pr_number_from_url(pr_url)
         }}

      {output, exit_code} ->
        {:error, failed(request, :gh_pr_create_failed, exit_code, output, head_branch, head_sha)}

      other ->
        {:error,
         failed(request, {:unexpected_command_result, other}, nil, nil, head_branch, head_sha)}
    end
  end

  defp run(%Request{} = request, executable, args) do
    opts = [cd: request.worktree_path, stderr_to_stdout: true]

    case request.command_runner do
      nil -> System.cmd(executable, args, opts)
      runner when is_function(runner, 3) -> runner.(executable, args, opts)
    end
  end

  defp stack_branch(request) do
    phase = request.phase_index |> Integer.to_string() |> String.pad_leading(3, "0")
    token = safe_token(request.task_id || request.phase_name || request.phase_id)
    "foreman/#{safe_token(request.run_id)}-stack/#{phase}-#{token}"
  end

  defp safe_token(value) do
    value
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "phase"
      token -> String.slice(token, 0, 48)
    end
  end

  defp parse_pr_json(output) do
    with {:ok, decoded} <- Jason.decode(output),
         url when is_binary(url) and url != "" <- Map.get(decoded, "url") do
      {:ok, url, Map.get(decoded, "number")}
    else
      _ -> {:error, {:unparsable_pr_view, output}}
    end
  end

  defp pr_url_from_output(output) do
    case Regex.run(~r"https://github\.com/[^\s]+", output) do
      [url | _] -> String.trim(url)
      nil -> nil
    end
  end

  defp pr_number_from_url(url) do
    case Regex.run(~r"/pull/(\d+)", url, capture: :all_but_first) do
      [digits] -> String.to_integer(digits)
      _ -> nil
    end
  end

  defp failed(%Request{} = request, reason) do
    %Failed{phase_id: request.phase_id, phase_index: request.phase_index, reason: reason}
  end

  defp failed(%Request{} = request, reason, exit_code, output) do
    %Failed{
      phase_id: request.phase_id,
      phase_index: request.phase_index,
      reason: reason,
      base_branch: request.base_branch,
      exit_code: exit_code,
      output: clean_output(output)
    }
  end

  defp failed(%Request{} = request, reason, exit_code, output, head_branch) do
    %Failed{
      phase_id: request.phase_id,
      phase_index: request.phase_index,
      reason: reason,
      head_branch: head_branch,
      base_branch: request.base_branch,
      exit_code: exit_code,
      output: clean_output(output)
    }
  end

  defp failed(%Request{} = request, reason, exit_code, output, head_branch, head_sha) do
    %Failed{
      phase_id: request.phase_id,
      phase_index: request.phase_index,
      reason: reason,
      head_branch: head_branch,
      head_sha: head_sha,
      base_branch: request.base_branch,
      exit_code: exit_code,
      output: clean_output(output)
    }
  end

  defp clean_output(nil), do: nil
  defp clean_output(output) when is_binary(output), do: String.trim(output)

  defp blank?(value), do: not is_binary(value) or value == ""
end
