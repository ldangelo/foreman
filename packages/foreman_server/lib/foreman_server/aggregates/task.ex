defmodule ForemanServer.Aggregates.Task do
  @moduledoc "Task aggregate: validates task lifecycle commands while preserving existing event names."
  @behaviour ForemanServer.Aggregate

  alias ForemanServer.{Aggregate, ProjectionStore}
  alias ForemanServer.AgentRuntime.JidoHarness.ForkSession
  alias ForemanServer.Projects.SourceBranch
  alias ForemanServer.Workflow.RunRepoSet

  defmodule Annotation do
    @moduledoc "An annotation on a task with enforced schema from TaskAnnotated."
    @enforce_keys [:body, :author, :created_at]
    defstruct [:body, :author, :created_at, metadata: %{}]
  end

  defmodule State do
    @enforce_keys [:exists?]
    defstruct [
      :exists?,
      :task_id,
      :project_id,
      :status,
      :approval_id,
      :approved_by,
      :approved_at,
      :run_id,
      :workflow_snapshot,
      :workflow_type,
      :trd_path,
      :failure_reason,
      :task_type,
      :title,
      :description,
      :priority,
      :acknowledged_run_id,
      :run_terminal_reason,
      :run_terminal_at,
      :prompt,
      dependencies: [],
      annotations: [],
      retry_history: [],
      provider_tracked: true
    ]
  end

  @valid_statuses MapSet.new(["open", "ready", "in_progress", "blocked", "closed", "failed"])

  # What a `TaskRunTerminated` with outcome `"cancelled"` settles its task's `failure_reason` to
  # (`apply_task_run_terminated/2`).
  @cancelled_failure_reason "run_cancelled"

  @doc """
  The `failure_reason` of a task that a cancelled run settled to `failed`.

  `ProjectionStore` folds the same `TaskRunTerminated` event, so it reads the value from here
  instead of repeating it.
  """
  @spec cancelled_failure_reason() :: String.t()
  def cancelled_failure_reason, do: @cancelled_failure_reason

  @impl true
  def initial_state,
    do: %State{
      exists?: false,
      task_id: nil,
      project_id: nil,
      status: nil,
      approval_id: nil,
      approved_by: nil,
      approved_at: nil,
      run_id: nil,
      workflow_snapshot: nil,
      workflow_type: nil,
      trd_path: nil,
      failure_reason: nil,
      task_type: nil,
      title: nil,
      description: nil,
      priority: nil,
      acknowledged_run_id: nil,
      run_terminal_reason: nil,
      run_terminal_at: nil,
      prompt: nil,
      dependencies: [],
      annotations: [],
      retry_history: [],
      provider_tracked: true
    }

  @impl true
  def apply_event(%State{} = state, event) do
    payload = Aggregate.event_payload(event)

    case Aggregate.event_type(event) do
      "TaskCreated" ->
        %State{
          state
          | exists?: true,
            task_id: Aggregate.get(payload, :task_id),
            project_id: Aggregate.get(payload, :project_id),
            status: Aggregate.get(payload, :status, "open"),
            task_type: Aggregate.get(payload, :task_type),
            workflow_type: Aggregate.get(payload, :workflow_type),
            trd_path: Aggregate.get(payload, :trd_path),
            title: Aggregate.get(payload, :title),
            description: Aggregate.get(payload, :description),
            priority: Aggregate.get(payload, :priority),
            dependencies: Aggregate.get(payload, :dependencies, []),
            prompt: Aggregate.get(payload, :prompt),
            provider_tracked: Aggregate.get(payload, :provider_tracked, true)
        }

      "TaskUpdated" ->
        %State{
          state
          | exists?: true,
            task_id: Aggregate.get(payload, :task_id) || state.task_id,
            status: Aggregate.get(payload, :status, state.status),
            title: Aggregate.get(payload, :title) || state.title,
            description: Aggregate.get(payload, :description) || state.description,
            priority: Aggregate.get(payload, :priority) || state.priority
        }

      "TaskApproved" ->
        %State{
          state
          | exists?: true,
            status: "ready",
            approval_id: Aggregate.get(payload, :approval_id),
            approved_by: Aggregate.get(payload, :approved_by),
            approved_at: Aggregate.get(payload, :approved_at),
            run_id: Aggregate.get(payload, :run_id),
            workflow_snapshot: Aggregate.get(payload, :workflow_snapshot)
        }

      "TaskDispatched" ->
        %State{
          state
          | exists?: true,
            status: "in_progress",
            run_id: Aggregate.get(payload, :run_id) || state.run_id
        }

      "TaskExecutionCompleted" ->
        %State{state | exists?: true, status: "closed", failure_reason: nil}

      "TaskExecutionFailed" ->
        %State{
          state
          | exists?: true,
            status: "failed",
            failure_reason: Aggregate.get(payload, :reason)
        }

      "TaskAnnotated" ->
        annotation = %Annotation{
          body: Aggregate.get(payload, :body),
          author: Aggregate.get(payload, :author),
          created_at: Aggregate.get(payload, :created_at),
          metadata: Map.drop(payload, [:body, :author, :created_at])
        }

        %State{state | exists?: true, annotations: state.annotations ++ [annotation]}

      "TaskDependencyAdded" ->
        %State{
          state
          | exists?: true,
            dependencies:
              Enum.uniq((state.dependencies || []) ++ [Aggregate.get(payload, :depends_on)])
        }

      "RunCompleted" ->
        maybe_apply_terminal_run(state, payload, "closed")

      "RunFailed" ->
        maybe_apply_terminal_run(state, payload, "failed")

      "TaskRunTerminated" ->
        apply_task_run_terminated(state, payload)

      "TaskRetried" ->
        apply_task_retried(state, payload)

      _ ->
        state
    end
  end

  @impl true
  def handle_command(state, %{type: "task.create", payload: payload}) do
    task_id = Aggregate.get(payload, :task_id) || Aggregate.get(payload, :id)

    with {:ok, task_id} <- Aggregate.required_binary(task_id, :task_id),
         :ok <- require_absent(state, task_id),
         :ok <- validate_status(Aggregate.get(payload, :status, "open")),
         :ok <- validate_project_allows_tasks(Aggregate.get(payload, :project_id)),
         {:ok, repo_fields} <- validate_repo_targets(Aggregate.get(payload, :project_id), payload),
         {:ok, fork_fields} <- validate_fork_session(payload),
         {:ok, source_fields} <- validate_source_branch(payload) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskCreated",
         payload:
           Map.merge(
             %{
               task_id: task_id,
               project_id: Aggregate.get(payload, :project_id),
               title: Aggregate.get(payload, :title, task_id),
               description: Aggregate.get(payload, :description),
               priority: Aggregate.get(payload, :priority),
               status: Aggregate.get(payload, :status, "open"),
               dependencies: Aggregate.get(payload, :dependencies, []),
               task_type: Aggregate.get(payload, :task_type) || Aggregate.get(payload, :type),
               workflow_type: Aggregate.get(payload, :workflow_type),
               trd_path: Aggregate.get(payload, :trd_path),
               source: Aggregate.get(payload, :source),
               external_id: Aggregate.get(payload, :external_id),
               external_link: Aggregate.get(payload, :external_link),
               dedupe_key: Aggregate.get(payload, :dedupe_key),
               integration_event_type: Aggregate.get(payload, :integration_event_type),
               planning_run_id: Aggregate.get(payload, :planning_run_id),
               planning_kind: Aggregate.get(payload, :planning_kind),
               planning_phase_id: Aggregate.get(payload, :planning_phase_id),
               trace_event_id: Aggregate.get(payload, :trace_event_id),
               prompt: Aggregate.get(payload, :prompt),
               provider_tracked: Aggregate.get(payload, :provider_tracked, true)
             },
             repo_fields
             |> Map.merge(fork_fields)
             |> Map.merge(source_fields)
           )
       }}
    end
  end

  def handle_command(state, %{type: "task.approve", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         :ok <- require_exists(state, task_id),
         :ok <- require_approvable(state),
         {:ok, approved_by} <-
           require_nonempty_string(Aggregate.get(payload, :approved_by), :approved_by),
         {:ok, approval_id} <-
           require_nonempty_string(Aggregate.get(payload, :approval_id), :approval_id),
         {:ok, run_id} <- require_nonempty_string(Aggregate.get(payload, :run_id), :run_id),
         {:ok, approved_at} <-
           require_nonempty_string(Aggregate.get(payload, :approved_at), :approved_at),
         :ok <- require_workflow_snapshot(Aggregate.get(payload, :workflow_snapshot)) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskApproved",
         payload: %{
           task_id: task_id,
           approval_id: approval_id,
           approved_by: approved_by,
           approved_at: approved_at,
           run_id: run_id,
           workflow_snapshot: Aggregate.get(payload, :workflow_snapshot)
         }
       }}
    end
  end

  # REMOVED: task.close — pruned per TRD-049

  def handle_command(state, %{type: "task.dispatch", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         :ok <- require_exists(state, task_id),
         :ok <- require_dispatchable(state) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskDispatched",
         payload: %{
           task_id: task_id,
           run_id: state.run_id,
           approval_id: state.approval_id
         }
       }}
    end
  end

  def handle_command(state, %{type: "task.execution_complete", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         :ok <- require_exists(state, task_id),
         :ok <- require_executing(state) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskExecutionCompleted",
         payload: %{
           task_id: task_id,
           run_id: state.run_id
         }
       }}
    end
  end

  def handle_command(state, %{type: "task.execution_fail", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         :ok <- require_exists(state, task_id),
         :ok <- require_executing(state) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskExecutionFailed",
         payload: %{
           task_id: task_id,
           run_id: state.run_id,
           reason: Aggregate.get(payload, :reason)
         }
       }}
    end
  end

  # REMOVED: task.add_dependency — pruned per TRD-049

  # `outcome` is optional. `"cancelled"` marks a run the operator cancelled: `RunExecutor` stops
  # such a run without a `task.execution_*` command, so nothing else would settle its task, and the
  # acknowledgement settles it (`apply_task_run_terminated/2`). A run that completed or failed is
  # settled by its executor and is acknowledged without an outcome.
  def handle_command(state, %{type: "task.run_terminated", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, outcome} <- validate_run_outcome(Aggregate.get(payload, :outcome)),
         :ok <- require_exists(state, task_id),
         :ok <- require_in_progress(state),
         :ok <- require_run_matches_bound(state, run_id) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskRunTerminated",
         payload:
           Aggregate.put_if(
             %{
               task_id: task_id,
               run_id: run_id,
               reason: Aggregate.get(payload, :reason),
               acknowledged_at: DateTime.utc_now() |> DateTime.to_iso8601()
             },
             :outcome,
             outcome
           )
       }}
    end
  end

  def handle_command(state, %{type: "task.retry", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         {:ok, ack_id} <-
           Aggregate.required_binary(
             Aggregate.get(payload, :acknowledged_run_id),
             :acknowledged_run_id
           ),
         :ok <- require_exists(state, task_id),
         :ok <- require_run_matches_bound(state, ack_id),
         :ok <- require_retriable(state) do
      {:ok,
       %{
         stream_id: "task:#{task_id}",
         event_type: "TaskRetried",
         payload: %{
           task_id: task_id,
           previous_run_id: state.run_id,
           reason: Aggregate.get(payload, :reason),
           retried_at: DateTime.utc_now() |> DateTime.to_iso8601()
         }
       }}
    end
  end

  def handle_command(state, %{type: "task.update", payload: payload}) do
    with {:ok, task_id} <- Aggregate.required_binary(Aggregate.get(payload, :task_id), :task_id),
         :ok <- require_exists(state, task_id),
         {:ok, _priority} <- validate_priority_update(Aggregate.get(payload, :priority)),
         {:ok, _status} <- validate_status_update(Aggregate.get(payload, :status)),
         :ok <- allow_transition(state, Aggregate.get(payload, :status)) do
      updates =
        [:title, :description, :priority, :status]
        |> Enum.filter(fn field -> Aggregate.get(payload, field) != nil end)
        |> Map.new(fn field -> {field, Aggregate.get(payload, field)} end)

      if map_size(updates) == 0 do
        {:error,
         {:invalid_command,
          "task.update requires at least one of title, description, priority, or status"}}
      else
        {:ok,
         %{
           stream_id: "task:#{task_id}",
           event_type: "TaskUpdated",
           payload: Map.put(updates, :task_id, task_id)
         }}
      end
    end
  end

  def handle_command(%State{} = _state, cmd) do
    {:error, {:unsupported_command, cmd.__struct__}}
  end

  defp maybe_apply_terminal_run(%State{} = state, payload, status) do
    if Aggregate.get(payload, :task_id) == Map.get(state, :task_id),
      do: %State{state | status: status},
      else: state
  end

  # `task.run_terminated` (and thus the subscription it triggers) MUST
  # only commit when the run it names is the run this task is currently
  # bound to. Mismatched run_ids are silently rejected — they signal a
  # stale subscriber re-fire, not a new remediation event. The
  # acknowledgement alone never transitions status: the design intent is
  # a two-step gate (acknowledge, then retry), and the executor settles a
  # completed or failed run's task itself (`task.execution_complete` /
  # `task.execution_fail`). The one exception is the `"cancelled"` outcome:
  # a cancelled run's executor stops without settling, so the event that
  # acknowledges the run also settles its task to `failed`. The task stays
  # bound to the run, so `task.retry` accepts it, and settling inside the
  # acknowledgement leaves no window for another command to land between
  # the two. `TaskRetried` is the only event that resets status back to
  # `open`.
  defp apply_task_run_terminated(%State{} = state, payload) do
    event_run_id = Aggregate.get(payload, :run_id)

    cond do
      not is_binary(event_run_id) or event_run_id == "" ->
        state

      event_run_id != state.run_id ->
        state

      true ->
        acknowledged = %State{
          state
          | exists?: true,
            acknowledged_run_id: event_run_id,
            run_terminal_reason: Aggregate.get(payload, :reason),
            run_terminal_at: Aggregate.get(payload, :acknowledged_at)
        }

        settle_run_outcome(acknowledged, Aggregate.get(payload, :outcome))
    end
  end

  defp settle_run_outcome(%State{} = state, "cancelled"),
    do: %State{state | status: "failed", failure_reason: @cancelled_failure_reason}

  defp settle_run_outcome(%State{} = state, nil), do: state

  # `task.retry` is the unconditional reset. The precondition guard at
  # handle-command time guarantees `state.run_id == state.acknowledged_run_id`,
  # so we trust the payload and clear every run-bound field the same way
  # `Approval.prepare/1` rebuilds them — and append to retry_history so the
  # operator path leaves a forensic trail.
  defp apply_task_retried(%State{} = state, payload) do
    previous_run_id = state.run_id
    retried_at = Aggregate.get(payload, :retried_at)
    reason = Aggregate.get(payload, :reason)

    history_entry = %{
      run_id: previous_run_id,
      reason: reason,
      retried_at: retried_at
    }

    %State{
      state
      | exists?: true,
        status: "open",
        approval_id: nil,
        approved_by: nil,
        approved_at: nil,
        run_id: nil,
        workflow_snapshot: nil,
        acknowledged_run_id: nil,
        failure_reason: nil,
        run_terminal_reason: nil,
        run_terminal_at: nil,
        retry_history: state.retry_history ++ [history_entry]
    }
  end

  defp require_absent(%State{exists?: true}, task_id),
    do: {:error, {:already_exists, :task, task_id}}

  defp require_absent(_state, _task_id), do: :ok

  defp require_exists(%State{exists?: true}, _task_id), do: :ok
  defp require_exists(_state, task_id), do: {:error, {:not_found, :task, task_id}}

  defp validate_status(nil), do: :ok

  defp validate_status(status) when is_binary(status) do
    if MapSet.member?(@valid_statuses, status),
      do: :ok,
      else: {:error, {:invalid_task_status, status}}
  end

  defp validate_status(status), do: {:error, {:invalid_task_status, status}}

  # The closed set of `task.run_terminated` outcomes. Only a cancel needs one; see
  # `handle_command/2` for `task.run_terminated`.
  defp validate_run_outcome(nil), do: {:ok, nil}
  defp validate_run_outcome("cancelled"), do: {:ok, "cancelled"}
  defp validate_run_outcome(outcome), do: {:error, {:invalid_run_outcome, outcome}}

  defp require_approvable(%State{status: "open"}), do: :ok

  defp require_approvable(%State{status: status}),
    do: {:error, {:task_not_approvable, status}}

  defp allow_transition(_state, nil), do: :ok

  defp allow_transition(%State{status: status}, new_status)
       when status == "merged" and new_status != status,
       do: {:error, {:invalid_task_transition, status, new_status}}

  defp allow_transition(_state, _new_status), do: :ok

  # Dispatch requires a fully-approved task with a bound run and approval id.
  defp require_dispatchable(%State{
         status: "ready",
         run_id: run_id,
         approval_id: approval_id
       })
       when is_binary(run_id) and run_id != "" and is_binary(approval_id) and approval_id != "",
       do: :ok

  defp require_dispatchable(%State{status: status, run_id: run_id, approval_id: approval_id}),
    do: {:error, {:task_not_dispatchable, status, run_id, approval_id}}

  defp require_executing(%State{status: "in_progress"}), do: :ok
  defp require_executing(%State{status: status}), do: {:error, {:task_not_executing, status}}
  defp require_in_progress(%State{status: "in_progress"}), do: :ok

  defp require_in_progress(%State{status: status}),
    do: {:error, {:task_not_in_progress, status}}

  # `task.retry` is the remediation for a terminal bound run. The
  # post-`run.fail` invariant (see RunExecutor.emit_phase_failure/4)
  # flips the task to `failed` in the same dispatch chain as the run
  # terminal transition, so the retry path accepts both `in_progress`
  # (legacy pre-invariant path where only the run went terminal) AND
  # `failed` (post-invariant path where both flipped). Anything else
  # (`closed`, `merged`, etc.) is rejected — the operator must
  # re-approve rather than retry.
  defp require_retriable(%State{status: "in_progress"}), do: :ok
  defp require_retriable(%State{status: "failed"}), do: :ok
  defp require_retriable(%State{status: status}), do: {:error, {:task_not_retriable, status}}

  defp require_run_matches_bound(%State{run_id: run_id}, run_id)
       when is_binary(run_id) and run_id != "",
       do: :ok

  defp require_run_matches_bound(%State{run_id: bound}, run_id),
    do: {:error, {:run_id_mismatch, bound, run_id}}

  defp validate_project_allows_tasks(nil), do: {:error, :project_id_required}

  defp validate_project_allows_tasks(project_id) do
    case ProjectionStore.project(project_id) do
      %{status: "archived"} -> {:error, {:project_archived, project_id}}
      %{status: "paused"} -> {:error, {:project_paused, project_id}}
      _ -> :ok
    end
  end

  # Optional repository targeting (E12 S9). A request naming neither `repo_id`
  # nor `repo_ids` adds no key to the event (single-repo events are unchanged).
  # Otherwise the request is validated against the project's registered
  # repositories (`{:unknown_repo, id}`, duplicates, an extra equal to the
  # primary, then the `max_repos_per_run` cap counting primary + extras). A
  # `repo_id` equal to the project primary is dropped (absent == project
  # primary); only a non-primary run primary and non-empty extras are written.
  defp validate_repo_targets(project_id, payload) do
    request = %{
      repo_id: Aggregate.get(payload, :repo_id),
      repo_ids: Aggregate.get(payload, :repo_ids)
    }

    case RunRepoSet.resolve(project_id, request, RunRepoSet.cap(project_id)) do
      {:ok, :single} ->
        {:ok, %{}}

      {:ok, %{primary: primary, extras: extras, project_primary_id: project_primary_id}} ->
        {:ok,
         %{}
         |> put_unless(:repo_id, primary.id, primary.id == project_primary_id)
         |> put_unless(:repo_ids, Enum.map(extras, & &1.id), extras == [])}

      {:error, _reason} = error ->
        error
    end
  end

  # Optional fork of a provider session (`adopt --continue --fork`). A task naming neither field
  # adds no key to its event (events of ordinary tasks are unchanged). One field without the other,
  # an unknown provider, or an id that is not safe as a CLI argument is refused, never stored.
  defp validate_fork_session(payload) do
    provider = Aggregate.get(payload, :fork_provider)
    session_id = Aggregate.get(payload, :fork_session_id)

    case ForkSession.validate(provider, session_id) do
      :none -> {:ok, %{}}
      :ok -> {:ok, %{fork_provider: provider, fork_session_id: session_id}}
      {:error, _reason} = error -> error
    end
  end

  # Optional branch the task's run is cut from (`adopt --continue --from-source-branch`). A task naming
  # none adds no key to its event (events of ordinary tasks are unchanged); a name that is not safe to
  # hand to git is refused, never stored.
  defp validate_source_branch(payload) do
    branch = Aggregate.get(payload, :source_branch)

    case SourceBranch.validate(branch) do
      :none -> {:ok, %{}}
      :ok -> {:ok, %{source_branch: branch}}
      {:error, _reason} = error -> error
    end
  end

  defp put_unless(map, _key, _value, true), do: map
  defp put_unless(map, key, value, false), do: Map.put(map, key, value)

  defp require_nonempty_string(value, _key) when is_binary(value) and value != "",
    do: {:ok, value}

  defp require_nonempty_string(value, key),
    do: {:error, {:missing_or_invalid, key, value}}

  defp require_workflow_snapshot(snapshot) when is_map(snapshot) and map_size(snapshot) > 0,
    do: :ok

  defp require_workflow_snapshot(snapshot),
    do: {:error, {:missing_or_invalid, :workflow_snapshot, snapshot}}

  defp validate_status_update(nil), do: {:ok, nil}

  defp validate_status_update(status) do
    case validate_status(status) do
      :ok -> {:ok, status}
      err -> err
    end
  end

  defp validate_priority_update(nil), do: {:ok, nil}
  defp validate_priority_update(p) when is_integer(p) and p >= 0 and p <= 4, do: {:ok, p}
  defp validate_priority_update(p), do: {:error, {:invalid_task_priority, p}}
end
