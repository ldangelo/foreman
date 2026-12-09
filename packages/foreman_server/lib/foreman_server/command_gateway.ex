defmodule ForemanServer.CommandGateway do
  @moduledoc """
  Sole in-process mutation gateway.

  Two entry points establish the trust boundary:

    * `dispatch_operator/3` — public operator commands. Currently allows
      `project.register`, `project.update`, `project.archive`,
      `project.reactivate`, `project.pause`, `project.resume`,
      `project.repo.add`, `project.repo.remove` (E12; `add` and a `project.update`
      that moves `path` are validated by `Projects.RepoValidation`), `task.create`, `task.approve`, `task.retry`,
      `task.update`, `run.cancel`, `run.pause`, `run.resume`, `run.remove`,
      `run.reset`, `run.steer`, `merge_approve`, `run.pr.merge`, `inbox.send`,
      `thread.resolve`, and `thread.reopen`. The
      command must carry `command_id`, `type`, and a `payload` map.
      `run.pr.merge` performs the real GitHub merge (see
      `ForemanServer.RunPrMerge`) before dispatching and replaces the caller's
      payload wholesale.
      `merge_approve` must name the head SHA the operator reviewed (`head_sha`): it is read back from
      GitHub first (`RunPrMerge.verify_head/3`) and pinned by the approval. A PR head observed
      later that differs voids the approval - `dispatch_system/2` re-holds the gate (`run.pr.rehold`,
      system-only) after every PR head observation, and `run.pr.merge` does after a merge attempt
      that found the head moved.
      `aggregate_id` is required except for `task.create` in no-id mode
      (where both `aggregate_id` and `payload.task_id` are absent); in that
      case the gateway resolves the backend issue ID automatically.
      Returns `{:error, {:command_not_allowed, type}}`
      for any other type.
    * `dispatch_system/2` — trusted OTP automation (overwatch, recovery,
      supervisor, dispatcher, etc.). The `type` is unrestricted.

  Both functions delegate to `CommandRouter.dispatch/2` after validating
  or enriching the command. Only `CommandGateway` calls the router
  outside of test code; an architecture test enforces this invariant.

  ## Operator command enrichment

  `task.approve` is enriched by `ForemanServer.Workflow.Approval.prepare/1`
  before dispatch. The command ID becomes the deterministic `approval_id`
  embedded in `TaskApproved`, the server stamps `approved_at` once, and
  the persisted workflow snapshot is loaded atomically with the
  approval. Client-supplied `approval_id`, `approved_at`, `run_id`, or
  `workflow_snapshot` is rejected.

  ## Idempotency

  Commands carrying a `command_id` produce a deterministic event UUID.
  Repeating a committed operator command returns the same `event_spec`
  without appending a new event. The `dispatch_operator` enrichment
  path is short-circuited when the task projection already records the
  same `approval_id`, allowing retry after a transient network failure
  to succeed even if the assets have since changed.
  """

  alias ForemanServer.{Aggregate, CommandRouter, PrEvidence, PrGate, ProjectionStore, Telemetry}
  alias ForemanServer.CommandTimeout
  alias ForemanServer.Aggregates.RunSlots
  alias ForemanServer.Projects.RepoValidation
  alias ForemanServer.TaskProvider.Registry
  alias ForemanServer.Workflow.Approval
  alias ForemanServer.Aggregates.Run
  alias ForemanServer.Workflow.ImplementationContext
  alias ForemanServer.CommandGateway.Caller
  alias ForemanServer.RunPrMerge

  require Logger

  # The ONE operator allowlist. `CommandController` reads it through
  # `command_endpoint_types/0`; nothing else keeps a copy.
  @schedule_operator_types ~w(schedule.create schedule.update schedule.pause schedule.resume schedule.delete)
  # E9: the operator PR-watch commands (fix threads, stop/start watching, create PR) are
  # declared once on the Run aggregate's PR rules and appended here. Merge is deliberately
  # not among them.
  @pr_operator_types ForemanServer.Aggregates.Run.PrWatch.operator_types() ++
                       ForemanServer.Aggregates.Run.repo_pr_operator_types()
  # Commands reachable through `POST /api/commands`.
  @command_endpoint_types ~w(project.register project.update project.environment.set project.archive project.reactivate project.pause project.resume project.adopt project.repo.add project.repo.remove task.create task.approve task.retry task.update run.cancel run.pause run.resume run.remove run.reset run.steer merge_approve run.pr.merge thread.resolve thread.reopen coordinator.message coordinator.restart) ++
                            @schedule_operator_types ++ @pr_operator_types
  # The commands a restricted `:seat` API credential may send through `POST /api/commands`
  # (see `ForemanServerWeb.Plugs.SeatRoleGate`): create a task, cancel a run, and ask for a PR
  # fix. Merge, waiving evidence, creating a PR, run/project lifecycle, steering, approvals and
  # coordinator/thread/schedule commands stay operator-only. Every entry must also be in
  # `@command_endpoint_types` (a test pins both).
  @seat_command_types ~w(task.create run.cancel) ++
                        ForemanServer.Aggregates.Run.PrWatch.fix_types()
  # `inbox.send` is sent only by the MCP tool `foreman_inbox_send` (it has no HTTP route),
  # so it is a gateway command that `POST /api/commands` deliberately does not accept.
  @gateway_only_operator_types ~w(inbox.send)
  @allowed_operator_types @command_endpoint_types ++ @gateway_only_operator_types
  # E8: agent tool-call decisions. Kept out of the long lists above so concurrent
  # allowlist edits do not collide. These address `tool_call:` streams only (never
  # the run's merge gate, which stays `merge_approve` / `run.pr.merge`).
  @approval_operator_types ~w(tool.approve tool.deny)
  # E8 operator answers to agent questions (`question:<run_id>:<question_id>`).
  @question_operator_types ~w(question.answer)
  # The PR watch's head observations: each records the head GitHub shows for a PR.
  @pr_head_observations ~w(run.pr.update run.pr.checks run.pr.review)
  # The merge gate's operator decisions, which `dispatch_system/2` never carries.
  @operator_only_gate_types ~w(merge_approve run.pr.waive_evidence)
  @rehold_timeout 5_000

  @type dispatch_result :: {:ok, map() | nil} | {:error, term()} | {:error, term(), term()}

  @doc """
  Every command type `dispatch_operator/3` accepts through the plain operator
  allowlist (the agent tool-call/question decisions are separate, see
  `decision_operator_types/0`). The single source of truth for the allowlist.
  """
  @spec operator_types() :: [String.t()]
  def operator_types, do: @allowed_operator_types

  @doc """
  The subset of `operator_types/0` reachable through `POST /api/commands`
  (everything except the gateway-only commands, i.e. `inbox.send`).
  """
  @spec command_endpoint_types() :: [String.t()]
  def command_endpoint_types, do: @command_endpoint_types

  @doc """
  The command types a `:seat` API credential may send through `POST /api/commands`:
  `task.create`, `run.cancel` and the three PR fix commands. A subset of
  `command_endpoint_types/0`; everything else (merge, evidence waiver, PR creation, ...) is
  operator-only.
  """
  @spec seat_command_types() :: [String.t()]
  def seat_command_types, do: @seat_command_types

  @doc "The `schedule.*` operator command types (a subset of `command_endpoint_types/0`)."
  @spec schedule_operator_types() :: [String.t()]
  def schedule_operator_types, do: @schedule_operator_types

  @doc "The E9 operator PR-watch command types (a subset of `command_endpoint_types/0`)."
  @spec pr_operator_types() :: [String.t()]
  def pr_operator_types, do: @pr_operator_types

  @doc "The agent tool-call and question decision types, accepted alongside `operator_types/0`."
  @spec decision_operator_types() :: [String.t()]
  def decision_operator_types, do: @approval_operator_types ++ @question_operator_types

  @doc """
  Dispatch a command originating from a public operator path, on behalf of an explicit
  `ForemanServer.CommandGateway.Caller`.

  A `:seat` caller is refused with `{:error, {:operator_only, type}}` for every command type
  outside `seat_command_types/0` (`type` is the value sent, or `nil` when it is not a string),
  and for a `task.create` that asks to `auto_approve` (the approval it would issue is
  `{:operator_only, "task.approve"}`). The check runs first: nothing is validated, enriched or
  dispatched for a refused seat. An `:operator` caller is not restricted.

  Required keys: `command_id`, `type`, `payload`.  `aggregate_id` is
  required except for `task.create` in no-id mode (both `aggregate_id`
  and `payload.task_id` absent), where the gateway resolves the backend
  issue ID and enriches the command automatically.
  Returns `{:error, {:command_not_allowed, type}}` when the type is
  not in `@allowed_operator_types`. Other invalid envelopes return
  `{:error, {:invalid_envelope, _}}` so callers can distinguish a
  malformed request from a domain error.
  """
  @spec dispatch_operator(map(), Caller.t(), integer()) :: dispatch_result()
  def dispatch_operator(command, %Caller{} = caller, timeout \\ 5_000) when is_map(command) do
    with :ok <- authorize_caller(caller, command),
         {:ok, normalized} <- normalize_operator_envelope(command),
         {:ok, prepared} <- prepare_operator_command(normalized),
         :ok <- validate_aggregate_id(prepared),
         {:ok, enriched} <- enrich_operator_command(prepared),
         {:ok, effected} <- perform_operator_side_effects(enriched) do
      case cancel_queued_run(effected, timeout) do
        {:cancelled_queued, result} -> result
        :not_queued -> dispatch_effected_operator_command(effected, timeout)
      end
    end
  end

  # The seat scope. The type is read exactly as `normalize_operator_envelope/1` reads it and must
  # be a binary equal to an allowlist entry (no trimming or case folding).
  defp authorize_caller(%Caller{role: :operator}, _command), do: :ok

  defp authorize_caller(%Caller{role: :seat}, command) do
    type = get_value(command, :type) || get_value(command, "type")

    cond do
      not (is_binary(type) and type in @seat_command_types) ->
        {:error, {:operator_only, if(is_binary(type), do: type, else: nil)}}

      # `auto_approve` makes `task.create` issue the matching `task.approve`: the approval is
      # operator-only, so a seat may not ask for it.
      type == "task.create" and seat_auto_approve?(command) ->
        {:error, {:operator_only, "task.approve"}}

      true ->
        :ok
    end
  end

  defp seat_auto_approve?(command) do
    payload = get_value(command, :payload) || get_value(command, "payload")

    is_map(payload) and
      (truthy?(get_value(payload, :auto_approve)) or truthy?(get_value(payload, "auto_approve")))
  end

  defp dispatch_effected_operator_command(effected, timeout) do
    case dispatch_and_emit_project_telemetry(effected, timeout) do
      {:ok, _} = result -> maybe_auto_approve(effected, result, timeout)
      other -> other
    end
  end

  # `run.cancel` for a run that is waiting for a run slot. Such a run has no `Run` aggregate yet
  # (`RunAdmission` answers `:slot_queued` before `run.start`), so the aggregate would refuse the
  # cancel as not found and the run would stay in its project's waiting list until the next boot. The
  # waiter is removed and the bound task acknowledged exactly as for a cancelled running run
  # (`task.run_terminated` with `outcome: "cancelled"`, the same command id `BootReconciliation`
  # uses, so the two converge): the task is settled `failed`, not left bound to a run that will never
  # start. Both command ids are per run: a replay is a no-op, and removing a run that is not (or no
  # longer) waiting is one too.
  defp cancel_queued_run(%{type: "run.cancel", payload: payload}, timeout) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")
    reason = get_value(payload, :reason) || get_value(payload, "reason") || "run_cancelled"

    case queued_slot_project(run_id) do
      nil ->
        :not_queued

      project_id ->
        {:cancelled_queued,
         remove_slot_waiter_and_ack_task(project_id, run_id, to_string(reason), timeout)}
    end
  end

  defp cancel_queued_run(_command, _timeout), do: :not_queued

  # The project whose `run_slots:<project_id>` queue holds `run_id` as a waiter, or nil. The run has
  # no aggregate, so its project is read from the task (or follow-up request) bound to it; a run
  # whose project cannot be resolved is not queued as far as this path can tell.
  defp queued_slot_project(run_id) when not is_binary(run_id) or run_id == "", do: nil

  defp queued_slot_project(run_id) do
    case Aggregate.load(Run, "run:#{run_id}") do
      {%Run.State{exists?: false}, _version} ->
        run_id
        |> candidate_projects()
        |> Enum.find(fn project_id ->
          Enum.any?(slot_state(project_id).waiters, &(&1.run_id == run_id))
        end)

      _run_exists ->
        nil
    end
  end

  defp candidate_projects(run_id) do
    from_tasks =
      run_id
      |> ProjectionStore.tasks_by_run_id()
      |> Enum.map(&(get_value(&1, :project_id) || get_value(&1, "project_id")))

    from_followup =
      case ProjectionStore.followup_request(run_id) do
        %{} = request -> [get_value(request, :project_id) || get_value(request, "project_id")]
        _ -> []
      end

    (from_tasks ++ from_followup)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp slot_state(project_id) do
    {slots, _version} = Aggregate.load(RunSlots, RunSlots.stream_id(project_id))
    slots
  end

  # The waiter goes first, then the task: acknowledging the task first would leave a window in which
  # a promotion starts a run whose task is already closed. A waiter promoted to holder between the
  # check and the removal makes the removal a no-op; the slot it now holds is then released, the same
  # command `Dispatcher.terminate_slot/2` sends for an ended run, so the cancel is not lost to the
  # promotion (the Dispatcher also refuses to start a run whose task is acknowledged).
  defp remove_slot_waiter_and_ack_task(project_id, run_id, reason, timeout) do
    removal = %{
      type: "run_slots.remove_waiter",
      command_id: "foreman:cancel-slot-remove-waiter:#{run_id}",
      aggregate_id: RunSlots.stream_id(project_id),
      payload: %{
        run_id: run_id,
        project_id: project_id,
        removed_at_ms: System.system_time(:millisecond),
        reason: reason
      }
    }

    with {:ok, _} <- dispatch_system(removal, timeout),
         :ok <- release_if_promoted(project_id, run_id, reason, timeout),
         :ok <- ack_cancelled_queued_tasks(run_id, reason, timeout) do
      {:ok, nil}
    end
  end

  defp release_if_promoted(project_id, run_id, reason, timeout) do
    if Map.has_key?(slot_state(project_id).holders, run_id) do
      release = %{
        RunSlots.release_command(project_id, run_id, reason)
        | command_id: "foreman:cancel-slot-release:#{run_id}"
      }

      with {:ok, _} <- dispatch_system(release, timeout), do: :ok
    else
      :ok
    end
  end

  defp ack_cancelled_queued_tasks(run_id, reason, timeout) do
    run_id
    |> ProjectionStore.tasks_by_run_id()
    |> Enum.reduce_while(:ok, fn task, :ok ->
      task_id = get_value(task, :task_id) || get_value(task, "task_id")

      ack = %{
        type: "task.run_terminated",
        command_id: "foreman:task-ack:#{task_id}:#{run_id}",
        aggregate_id: "task:#{task_id}",
        payload: %{
          task_id: task_id,
          run_id: run_id,
          reason: reason,
          outcome: "cancelled",
          acknowledged_at:
            DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
        }
      }

      case dispatch_system(ack, timeout) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Dispatch a command originating from trusted OTP automation.

  The router contract remains `{:ok, event_spec | nil} | {:error, _}`.
  Every new workflow command MUST carry a deterministic `command_id`
  so the actor can deduplicate retries by event UUID.

  No enrichment is applied — the caller's payload is dispatched as-is.
  `task.approve` dispatched here MUST already carry a valid
  `approval_id` (and any other fields the `Task` aggregate's guards
  require) or it fails `{:missing_or_invalid, :approval_id, nil}`; see
  `dispatch_system_approval/2` for the one caller (`BeadsWatcher`'s
  TRD-007 auto-approval) that needs the operator path's enrichment
  applied to an as-yet-unapproved payload.
  """
  @spec dispatch_system(map(), integer()) :: dispatch_result()
  def dispatch_system(command, timeout \\ 5_000)

  # `merge_approve` and `run.pr.waive_evidence` are the operator's decisions on the merge gate: the
  # gateway's operator path stamps the evidence they are decided on (`gate_evidence/2`, the policy
  # version), so a system caller would hand the aggregate a stamp nobody checked. They are refused
  # here with a typed error and nothing is dispatched.
  def dispatch_system(%{type: type}, _timeout) when type in @operator_only_gate_types,
    do: {:error, {:operator_only, type}}

  # `run.repo.request` (E12 S10) is system-authored: a thread asks to add a
  # repository to its own run. The decision procedure, its side effects and
  # its audit event live in `Workflow.RunRepoRequest`; there is no aggregate
  # command of this name and it is NOT in `@allowed_operator_types`.
  def dispatch_system(%{type: "run.repo.request"} = command, _timeout) do
    ForemanServer.Workflow.RunRepoRequest.execute(command)
  end

  # `task.fanout` (E12 S11): one single-repo task per repository, looped over
  # `task.create` by `Workflow.TaskFanout`. System-only, like the above.
  def dispatch_system(%{type: "task.fanout"} = command, _timeout) do
    ForemanServer.Workflow.TaskFanout.execute(command)
  end

  # A PR head observation records what GitHub shows, and is then checked against the operator's
  # approval of that PR. An approval pins the head the operator reviewed, so a head that differs
  # voids it: the gate returns to pending (`run.pr.rehold`) until the operator approves the new
  # head. The check runs even when the router deduplicated the observation (a PR that returns to an
  # earlier head repeats the command id and appends nothing), because the approval it voids may be
  # newer than that record. If the re-hold cannot be recorded the observation is reported as
  # failed, so its sender retries; a merge attempt re-checks against GitHub regardless.
  def dispatch_system(%{type: type} = command, timeout) when type in @pr_head_observations do
    with {:ok, _spec} = observed <- dispatch_and_emit_project_telemetry(command, timeout),
         :ok <- hold_observed_head(command, timeout) do
      observed
    end
  end

  def dispatch_system(command, timeout) when is_map(command) do
    with :ok <- require_durable_store_for_gate(command) do
      dispatch_and_emit_project_telemetry(command, timeout)
    end
  end

  @doc """
  Dispatch a `task.approve` command with the same enrichment
  (`approval_id`, `approved_at`, `run_id`, `workflow_snapshot`,
  `workflow_name`, `workflow_digest`) the operator path applies via
  `enrich_operator_command/1`, without routing through
  `dispatch_operator/3` — deliberately scoped to a dedicated function
  rather than folded into `dispatch_system/2` itself: some trusted
  system callers (test harnesses seeding state directly, e.g.
  `RunExecutorCommandTest.dispatch_system!/3`) dispatch
  `task.approve`-shaped commands through `dispatch_system/2` with
  their OWN already-complete payload (including a pre-supplied
  `approval_id`) and never want this enrichment re-derived — it would
  override the caller's `workflow_type`/`task_type` and can fail
  outright if `Approval.prepare/2` tries to load a workflow manifest
  the caller's `task_type` was never meant to name. `BeadsWatcher`'s
  TRD-007 auto-approval is the sole caller: it dispatches `task.approve`
  via this function rather than `dispatch_operator/3` because the
  watcher is system automation, not an operator (see the watcher's own
  moduledoc and `beads_watcher_pipeline_test.exs`'s
  `operator_calls() == []` assertion), and its payload genuinely has no
  `approval_id` yet — enrichment here is what makes that dispatch
  succeed without also duplicating `enrich_approval_via_workflow/2`'s
  logic (AGENTS.md §5.7).
  """
  @spec dispatch_system_approval(map(), integer()) :: dispatch_result()
  def dispatch_system_approval(%{type: "task.approve"} = command, timeout \\ 5_000) do
    with {:ok, enriched} <- enrich_operator_command(command) do
      dispatch_and_emit_project_telemetry(enriched, timeout)
    end
  end

  @doc """
  Dispatch a `task.retry` command with the operator path's enrichment
  (`enrich_operator_command/1`: the bound run must be terminal, and its evidence is
  attached to the payload), without the `dispatch_operator/3` allow-list.

  The sole caller is `BeadsWatcher`: when an operator re-opens a bead whose task's
  run failed, the watcher retries the task on the operator's behalf. It is system
  automation, not an operator, so it goes through the trusted path like
  `dispatch_system_approval/2`, while the aggregate still validates the evidence
  (`task.retry` on a task whose bound run is not terminal is refused).
  """
  @spec dispatch_system_retry(map(), integer()) :: dispatch_result()
  def dispatch_system_retry(%{type: "task.retry"} = command, timeout \\ 5_000) do
    with {:ok, enriched} <- enrich_operator_command(command) do
      dispatch_and_emit_project_telemetry(enriched, timeout)
    end
  end

  # `merge_approve` pins the head the operator reviewed. That head is read back from GitHub here,
  # before dispatch and never inside the aggregate (a network read, and the actor re-runs
  # `handle_command/2` on a version conflict): an approval naming a head the PR does not have is
  # refused with both SHAs, and one that cannot be checked is refused too. The approval's own
  # fields are checked first with the aggregate's check (`Run.validate_approval/1`), so a
  # malformed or unauthorized approval cannot make the server read GitHub at all.
  defp perform_operator_side_effects(%{type: "merge_approve", payload: payload} = command) do
    with :ok <- validate_acknowledgement(payload),
         {:ok, _approval, observed} <- observe_named_head(payload) do
      gate_evidence(command, observed)
    end
  end

  # `run.pr.waive_evidence` (TRD-012) is pinned to a head like `merge_approve`, so the named head
  # is read back from GitHub through the same helper and a head that is not GitHub's is refused.
  # The policy version is then stamped from the project's policy as it stands now, replacing
  # anything the caller sent: the operator cannot name one. A policy that cannot be read refuses
  # the waiver (`{:policy_unavailable, _}`) and a project whose gate is off refuses it with
  # `:gate_off`, because a waiver without a policy covers nothing. A run the aggregate does not
  # know is left to the aggregate's own typed refusal.
  defp perform_operator_side_effects(%{type: "run.pr.waive_evidence", payload: payload} = command) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")

    with {:ok, _approval} <- verify_named_head(payload) do
      case Aggregate.load(Run, "run:#{run_id}") do
        {%Run.State{exists?: true, project_id: project_id}, _version} ->
          stamp_policy_version(command, project_id)

        _unknown_run ->
          {:ok, command}
      end
    end
  end

  # `run.pr.merge` is the one operator command with an external effect: the real
  # GitHub merge. It runs here, before dispatch, and never inside the aggregate
  # (the actor re-runs `handle_command/2` on a version conflict, which would
  # repeat it). The returned payload replaces the caller's wholesale — it is built
  # from the stored `PrReady`, so a client cannot retarget the merge. A merge refused because
  # GitHub shows another head than the approved one also voids that approval (whether or not the
  # PR watch had seen the push yet): the gate is re-held so the operator can approve the new head,
  # instead of the PR staying approved and unmergeable. Every other type passes through untouched.
  defp perform_operator_side_effects(%{type: "run.pr.merge", payload: payload} = command) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")
    repo_id = get_value(payload, :repo_id) || get_value(payload, "repo_id")

    with :ok <- valid_merge_ids(run_id, repo_id) do
      case RunPrMerge.execute(run_id, repo_id) do
        {:ok, merge_payload} ->
          {:ok, %{command | payload: merge_payload}}

        {:error, {:head_moved_since_approval, _approved, live}} = moved ->
          rehold_after_refused_merge(run_id, repo_id, live)
          moved

        {:error, _reason} = refused ->
          refused
      end
    end
  end

  # `run.pr.retry` re-opens one repository's PR from its preserved worktree before
  # dispatch (impure, so never inside the aggregate). Idempotent: a repository
  # that already has its PR returns it again. Nothing to propose is an error, not
  # a silent success: the operator asked for a PR.
  defp perform_operator_side_effects(%{type: "run.pr.retry", payload: payload} = command) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")
    repo_id = get_value(payload, :repo_id) || get_value(payload, "repo_id")

    with :ok <- valid_repo_id(repo_id, false),
         {:ok, url} <- retry_repo_pr(run_id, repo_id) do
      {:ok, %{command | payload: Map.put(payload, :pr_url, url)}}
    end
  end

  # `project.repo.add` and a `project.update` that moves the primary `path` run
  # the impure repository checks (realpath, git work tree, remote identity)
  # here, never inside the aggregate. The canonical path replaces the caller's,
  # so the aggregate's pure uniqueness check compares realpaths. Nothing is
  # cloned. An unknown project falls through so the aggregate reports it.
  defp perform_operator_side_effects(%{type: "project.repo.add", payload: payload} = command) do
    project_id = get_value(payload, :project_id)

    with {:ok, repos} <- known_repositories(project_id),
         {:ok, info} <- RepoValidation.check_candidate(get_value(payload, :path), repos) do
      {:ok, %{command | payload: Map.put(payload, :path, info.path)}}
    else
      :unknown_project -> {:ok, command}
      {:error, _} = error -> error
    end
  end

  defp perform_operator_side_effects(%{type: "project.update", payload: payload} = command) do
    project_id = get_value(payload, :project_id)
    path = get_value(payload, :path)

    with :ok <- require_durable_store_for_gate(command),
         true <- is_binary(path),
         {:ok, [%{path: current} | _] = repos} <- known_repositories(project_id),
         true <- current != path do
      case RepoValidation.check_candidate(path, repos, replacing: RepoValidation.primary_id()) do
        {:ok, info} -> {:ok, %{command | payload: Map.put(payload, :path, info.path)}}
        {:error, _} = error -> error
      end
    else
      {:error, _} = error -> error
      _ -> {:ok, command}
    end
  end

  # `project.register` applies settings too, so it can turn the merge gate on.
  defp perform_operator_side_effects(%{type: "project.register"} = command) do
    with :ok <- require_durable_store_for_gate(command), do: {:ok, command}
  end

  # `run.pr.create` opens the real PR (and records the association) before dispatch, for
  # the same reason: the aggregate may be re-run on a version conflict.
  defp perform_operator_side_effects(%{type: "run.pr.create", payload: payload} = command) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")

    with {:ok, create_payload} <- ForemanServer.PrCreate.execute(run_id) do
      # One `PrCreated` per opened PR: the id is derived from the PR, so a retry after a
      # failed dispatch (or a concurrent second click) replays the same command.
      {:ok,
       %{
         command
         | command_id:
             "pr_create:#{run_id}:#{ForemanServer.PrObservation.url_hash(create_payload.pr_url)}",
           payload: Map.put(create_payload, :created_by, nil)
       }}
    end
  end

  defp perform_operator_side_effects(command), do: {:ok, command}

  defp stamp_policy_version(%{payload: payload} = command, project_id) do
    case PrEvidence.project_policy(project_id) do
      {:ok, %{version: version}} ->
        stamped =
          payload |> Map.delete("policy_version") |> Map.put(:policy_version, version)

        {:ok, %{command | payload: stamped}}

      {:ok, nil} ->
        {:error, :gate_off}

      {:error, {:policy_unavailable, _reason}} = unavailable ->
        unavailable
    end
  end

  # The shared head check of the commands that pin a head: the repository id, the operator's own
  # fields (`Run.validate_approval/1`, so a malformed or unauthorized request cannot make the
  # server read GitHub) and then GitHub's head for the PR the gate holds.
  defp verify_named_head(payload) do
    with {:ok, approval, _observed} <- observe_named_head(payload), do: {:ok, approval}
  end

  # The same, keeping what GitHub showed: `observed` is `%{pr_url, status}` (`RunPrMerge.observe_head/3`)
  # or `nil` when the gate is not pending.
  defp observe_named_head(payload) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")
    repo_id = get_value(payload, :repo_id) || get_value(payload, "repo_id")

    with :ok <- valid_repo_id(gate_repo(repo_id), true),
         {:ok, approval} <- Run.validate_approval(payload),
         {:ok, observed} <- RunPrMerge.observe_head(run_id, gate_repo(repo_id), approval.head_sha) do
      {:ok, approval, observed}
    end
  end

  # TRD-022: the approval is decided on evidence read for it. After the head check (one GitHub
  # read, `observed`) the project's policy is read as it stands now. A policy that cannot be
  # read refuses (never gate off). Gate off (a nil policy) is refused with
  # `:gate_off_not_acknowledged` unless the operator passed `acknowledge_gate_off: true` for this
  # approval (AC-001-3); an acknowledged one dispatches nothing and stamps a nil policy, and the
  # flag goes on to the aggregate, which records it. For a gated project the flag is dropped
  # (there is nothing to acknowledge), the durable-store guard is applied again, the evidence batch
  # (`run.pr.update`, a forced `run.pr.checks` with a fresh nonce, `run.pr.risk`) is built from the
  # SAME `PrStatus` and dispatched in order, and the approval is stamped with `evidence`
  # (`policy`, `checks_ref`, `now_ms`), which replaces anything the caller sent. A command of the
  # batch that fails refuses the approval (fail closed). A gate that is not pending is left to
  # the aggregate's own refusal (it refuses an approval with no stamped evidence, so none can be
  # recorded there, acknowledged or not); only the caller's `evidence` and `acknowledge_gate_off`
  # keys are dropped.
  defp gate_evidence(%{payload: payload} = command, nil),
    do: {:ok, drop_evidence(command, payload)}

  defp gate_evidence(%{payload: payload} = command, %{pr_url: pr_url, status: status}) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")
    repo_id = gate_repo(get_value(payload, :repo_id) || get_value(payload, "repo_id"))
    now_ms = System.system_time(:millisecond)

    with {:ok, policy} <- run_policy(run_id) do
      case policy do
        nil ->
          if acknowledged?(payload) do
            evidence = %{policy: nil, checks_ref: nil, now_ms: now_ms}
            {:ok, put_evidence(command, payload, evidence)}
          else
            {:error, :gate_off_not_acknowledged}
          end

        %{} ->
          with :ok <- ForemanServer.Idempotency.KeyStore.require_durable(),
               nonce = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
               {:ok, batch} <-
                 evidence_batch(run_id, repo_id, pr_url, status, policy, nonce, now_ms),
               :ok <- dispatch_evidence_batch(run_id, batch) do
            evidence = %{policy: policy, checks_ref: nonce, now_ms: now_ms}
            {:ok, put_evidence(command, Map.delete(payload, :acknowledge_gate_off), evidence)}
          end
      end
    end
  end

  # `acknowledge_gate_off` is optional and, when sent, a boolean: anything else is a malformed
  # request (AGENTS.md 5.3), refused before GitHub is read. The key is atomized by
  # `normalize_payload_keys/1` like every payload key, and read here by its atom only.
  defp validate_acknowledgement(payload) do
    case Map.fetch(payload, :acknowledge_gate_off) do
      :error -> :ok
      {:ok, flag} when is_boolean(flag) -> :ok
      {:ok, _not_a_boolean} -> {:error, {:missing_or_invalid, :acknowledge_gate_off}}
    end
  end

  defp acknowledged?(payload), do: Map.get(payload, :acknowledge_gate_off) == true

  defp drop_evidence(command, payload) do
    %{
      command
      | payload:
          payload
          |> Map.delete(:evidence)
          |> Map.delete("evidence")
          |> Map.delete(:acknowledge_gate_off)
    }
  end

  defp put_evidence(command, payload, evidence) do
    %{command | payload: payload |> Map.delete("evidence") |> Map.put(:evidence, evidence)}
  end

  # The policy of the run's project as it stands now: an unknown run, an unknown project or a
  # projection that does not answer is `{:policy_unavailable, _}`, never gate off.
  # `:merge_gate_readers` (`[run: (run_id -> map | nil), project: (project_id -> map | nil)]`) is
  # a seam for the two projection reads that only a test build honours; a production build always
  # reads the real projection and never looks at the application environment.
  @gate_readers_seam? Mix.env() == :test

  defp gate_readers do
    if @gate_readers_seam?,
      do: Application.get_env(:foreman_server, :merge_gate_readers, []),
      else: []
  end

  defp run_policy(run_id) do
    readers = gate_readers()
    run_reader = Keyword.get(readers, :run, &ProjectionStore.run/1)

    case run_reader.(run_id) do
      %{project_id: project_id} ->
        case Keyword.fetch(readers, :project) do
          {:ok, project_reader} -> PrEvidence.project_policy(project_id, project_reader)
          :error -> PrEvidence.project_policy(project_id)
        end

      _no_run ->
        {:error, {:policy_unavailable, :run_unknown}}
    end
  catch
    :exit, reason -> {:error, {:policy_unavailable, {:exit, reason}}}
  end

  defp evidence_batch(run_id, repo_id, pr_url, status, policy, nonce, now_ms) do
    previous =
      run_id |> ProjectionStore.pr_watch() |> Enum.find(&(&1.pr_url == pr_url))

    case ForemanServer.PrObservation.commands(
           run_id,
           pr_url,
           status,
           previous,
           ForemanServer.PrUpdate.payload_repo_id(run_id, repo_id),
           policy: policy,
           force: %{nonce: nonce, now_ms: now_ms}
         ) do
      {:ok, batch} -> {:ok, batch}
      {:error, reason} -> evidence_refused(run_id, "observation", reason)
    end
  catch
    :exit, reason -> evidence_refused(run_id, "observation", {:exit, reason})
  end

  # Each command of the batch is dispatched with `dispatch_system/2`'s own 5 s bound (the gate's
  # batch does not share the caller's `timeout`: at most three commands, each with its own
  # bound). A command that times out (an exit) refuses the approval like a rejected one.
  defp dispatch_evidence_batch(run_id, batch) do
    Enum.reduce_while(batch, :ok, fn command, :ok ->
      case dispatch_batch_command(command) do
        {:ok, _spec} -> {:cont, :ok}
        {:error, reason} -> {:halt, evidence_refused(run_id, command.type, reason)}
      end
    end)
  end

  defp dispatch_batch_command(command) do
    dispatch_system(command)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp evidence_refused(run_id, type, reason) do
    Logger.error(
      "merge_approve run_id=#{run_id}: evidence not recorded (#{type}): #{inspect(reason)}"
    )

    Telemetry.execute([:foreman_server, :merge_gate, :evidence_refused], %{}, %{
      run_id: run_id,
      type: type,
      reason: reason
    })

    {:error, {:evidence_not_recorded, type, reason}}
  end

  # Enabling `required_checks` (`[]` included) turns the merge gate on, and the gate's approvals
  # depend on the idempotency store surviving a restart (P-3). Refused before dispatch, so nothing
  # is appended, whichever path carries the command (operator envelope or `dispatch_system/2`).
  # Clearing the setting, or touching other settings, is never refused here.
  defp require_durable_store_for_gate(%{type: type, payload: payload})
       when type in ["project.update", "project.register"] and is_map(payload) do
    case Map.get(
           ForemanServer.Aggregates.Project.Settings.changed_keys(payload),
           :required_checks
         ) do
      :set -> ForemanServer.Idempotency.KeyStore.require_durable()
      _ -> :ok
    end
  end

  defp require_durable_store_for_gate(_command), do: :ok

  defp known_repositories(project_id) when is_binary(project_id) do
    case ProjectionStore.project_repositories(project_id) do
      nil -> :unknown_project
      repos -> {:ok, repos}
    end
  end

  defp known_repositories(_project_id), do: :unknown_project

  # A merge addresses the run's primary repository without a `repo_id`; a retry
  # always names one. Anything but a non-empty binary is malformed, never primary.
  defp valid_merge_ids(_run_id, repo_id), do: valid_repo_id(repo_id, true)

  defp valid_repo_id(nil, true), do: :ok
  defp valid_repo_id(repo_id, _optional) when is_binary(repo_id) and repo_id != "", do: :ok
  defp valid_repo_id(_repo_id, _optional), do: {:error, {:missing_or_invalid, :repo_id}}

  defp retry_repo_pr(run_id, repo_id) do
    case ForemanServer.Workflow.RepoPr.retry(run_id, repo_id) do
      {:ok, url} -> {:ok, url}
      :noop -> {:error, {:nothing_to_propose, repo_id}}
      {:error, _} = error -> error
    end
  end

  # `""` addresses the primary repository exactly like an absent `repo_id`.
  defp gate_repo(""), do: nil
  defp gate_repo(repo_id), do: repo_id

  defp hold_observed_head(%{payload: payload}, timeout) do
    hold_stale_approval(
      get_value(payload, :run_id) || get_value(payload, "run_id"),
      gate_repo(get_value(payload, :repo_id) || get_value(payload, "repo_id")),
      get_value(payload, :head_sha) || get_value(payload, "head_sha"),
      get_value(payload, :pr_url) || get_value(payload, "pr_url"),
      timeout
    )
  end

  defp rehold_after_refused_merge(run_id, repo_id, live_head) do
    case hold_stale_approval(run_id, gate_repo(repo_id), live_head, nil, @rehold_timeout) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "run #{run_id}: merge refused (head moved to #{live_head}) but the stale approval " <>
            "could not be re-held: #{inspect(reason)}"
        )
    end
  end

  # Void `repo_id`'s approval if it no longer covers `head_sha` (see `PrGate.rehold_command/4`).
  defp hold_stale_approval(run_id, repo_id, head_sha, pr_url, timeout)
       when is_binary(run_id) and is_binary(head_sha) do
    case PrGate.rehold_command(run_id, repo_id, head_sha, pr_url) do
      :current ->
        :ok

      {:ok, rehold} ->
        case dispatch_and_emit_project_telemetry(rehold, timeout) do
          {:ok, _spec} -> :ok
          {:error, reason} -> {:error, {:merge_gate_rehold_failed, reason}}
          {:error, reason, detail} -> {:error, {:merge_gate_rehold_failed, {reason, detail}}}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Operator envelope
  # ---------------------------------------------------------------------------

  defp normalize_operator_envelope(command) do
    command_id = get_value(command, :command_id) || get_value(command, "command_id")
    aggregate_id = get_value(command, :aggregate_id) || get_value(command, "aggregate_id")
    type = get_value(command, :type) || get_value(command, "type")
    payload = get_value(command, :payload) || get_value(command, "payload") || %{}

    payload_task_id =
      if is_map(payload) do
        get_value(payload, :task_id) || get_value(payload, "task_id")
      else
        nil
      end

    cond do
      not is_binary(command_id) or command_id == "" ->
        {:error, {:invalid_envelope, :missing_command_id}}

      not is_binary(type) or type == "" ->
        {:error, {:invalid_envelope, :missing_type}}

      not is_map(payload) ->
        {:error, {:invalid_envelope, :invalid_payload}}

      type not in @allowed_operator_types and type not in @approval_operator_types and
          type not in @question_operator_types ->
        {:error, {:command_not_allowed, type}}

      type == "task.create" and is_map(payload) and
        (aggregate_id == nil or aggregate_id == "") and
          (is_nil(payload_task_id) or payload_task_id == "") ->
        {:ok,
         %{
           command_id: command_id,
           aggregate_id: nil,
           type: type,
           payload: normalize_payload_keys(payload)
         }}

      # `schedule.create` without an aggregate id: `prepare_operator_command/1`
      # generates the schedule id (like `task.create`'s no-id mode).
      type == "schedule.create" and (aggregate_id == nil or aggregate_id == "") ->
        {:ok,
         %{
           command_id: command_id,
           aggregate_id: nil,
           type: type,
           payload: normalize_payload_keys(payload)
         }}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :missing_aggregate_id}}

      true ->
        normalized_payload = normalize_payload_keys(payload)

        {:ok,
         %{
           command_id: command_id,
           aggregate_id: aggregate_id,
           type: type,
           payload: normalized_payload
         }}
    end
  end

  defp validate_aggregate_id(%{
         type: "project.register",
         aggregate_id: aggregate_id,
         payload: payload
       }) do
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("project", project_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{
         type: "project.update",
         aggregate_id: aggregate_id,
         payload: payload
       }) do
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("project", project_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{
         type: "project.archive",
         aggregate_id: aggregate_id,
         payload: payload
       }) do
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("project", project_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{
         type: type,
         aggregate_id: aggregate_id,
         payload: payload
       })
       when type in [
              "project.reactivate",
              "project.pause",
              "project.resume",
              "project.adopt",
              "project.environment.set",
              "project.repo.add",
              "project.repo.remove"
            ] do
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("project", project_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: "task.create", aggregate_id: aggregate_id, payload: payload}) do
    external_id = Map.get(payload, :external_id)
    task_id = get_value(payload, :task_id) || get_value(payload, "task_id")
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")
    gateway_resolved? = Map.get(payload, :gateway_resolved_external_id?) == true

    cond do
      external_id != nil and not gateway_resolved? ->
        {:error, :external_id_not_allowed_via_operator}

      gateway_resolved? and
          (not is_binary(task_id) or task_id == "" or external_id != task_id) ->
        {:error, {:invalid_envelope, :gateway_resolved_external_id_mismatch}}

      not gateway_resolved? and (not is_binary(task_id) or task_id == "") ->
        {:error, {:invalid_envelope, :missing_task_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("task", task_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      # A non-list `dependencies` is refused at the boundary rather than
      # normalized, because every downstream default turns it into "no
      # dependencies" — the read model used `|| []`, which per AGENTS.md §5.4b
      # collapses `false` and `nil` alike and loses the signal. A task created
      # with `dependencies: false` then approved and dispatched with no checks
      # at all, which is precisely the inertness the guard exists to close,
      # re-entered through malformed input. Absent stays absent; anything
      # present must be a list (§5.3: absent and malformed are different).
      not valid_dependencies?(get_value(payload, :dependencies)) ->
        {:error, {:invalid_envelope, :invalid_dependencies}}

      is_binary(project_id) and project_id != "" ->
        case ProjectionStore.project_projection(project_id) do
          nil -> {:error, {:project_not_found, project_id}}
          %{archived?: true} -> {:error, {:project_archived, project_id}}
          %{status: "paused"} -> {:error, {:project_paused, project_id}}
          _ -> :ok
        end

      true ->
        {:error, {:invalid_envelope, :missing_project_id}}
    end
  end

  defp validate_aggregate_id(
         %{
           type: "task.approve",
           aggregate_id: aggregate_id,
           payload: payload
         } = command
       ) do
    task_id = get_value(payload, :task_id) || get_value(payload, "task_id")

    cond do
      not is_binary(task_id) or task_id == "" ->
        {:error, {:invalid_envelope, :missing_task_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("task", task_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      reserved_approval_field?(payload) ->
        {:error, {:invalid_envelope, :reserved_approval_field}}

      true ->
        case ProjectionStore.task_projection(task_id) do
          nil -> {:error, {:task_not_found, task_id}}
          task -> require_dependencies_satisfied(task, command)
        end
    end
  end

  defp validate_aggregate_id(%{type: "task.retry", aggregate_id: aggregate_id, payload: payload}) do
    task_id = get_value(payload, :task_id) || get_value(payload, "task_id")

    cond do
      not is_binary(task_id) or task_id == "" ->
        {:error, {:invalid_envelope, :missing_task_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("task", task_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: "task.update", aggregate_id: aggregate_id, payload: payload}) do
    task_id = get_value(payload, :task_id) || get_value(payload, "task_id")

    cond do
      not is_binary(task_id) or task_id == "" ->
        {:error, {:invalid_envelope, :missing_task_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("task", task_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  # The PR operator commands address `run:<id>` exactly like the run commands above.
  defp validate_aggregate_id(%{type: type} = command) when type in @pr_operator_types,
    do: validate_aggregate_id(%{command | type: "run.cancel"})

  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in [
              "run.cancel",
              "run.pause",
              "run.resume",
              "run.remove",
              "run.reset",
              "run.steer",
              "merge_approve",
              "run.pr.merge"
            ] do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, {:invalid_envelope, :missing_run_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("run", run_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  # An answer addresses exactly one `question:` stream (never a run).
  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in @question_operator_types do
    run_id = get_value(payload, :run_id)
    question_id = get_value(payload, :question_id)

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, {:invalid_envelope, :missing_run_id}}

      not is_binary(question_id) or question_id == "" ->
        {:error, {:invalid_envelope, :missing_question_id}}

      aggregate_id != ForemanServer.Aggregates.OperatorQuestion.stream_id(run_id, question_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  # A tool decision addresses exactly one `tool_call:` stream; the aggregate id
  # must be that stream, so `tool.approve|deny` can never be pointed at a run
  # (merge gate) or any other aggregate.
  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in @approval_operator_types do
    run_id = get_value(payload, :run_id)
    tool_call_id = get_value(payload, :tool_call_id)

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, {:invalid_envelope, :missing_run_id}}

      not is_binary(tool_call_id) or tool_call_id == "" ->
        {:error, {:invalid_envelope, :missing_tool_call_id}}

      aggregate_id != ForemanServer.Aggregates.ToolCall.stream_id(run_id, tool_call_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in @schedule_operator_types do
    project_id = get_value(payload, :project_id)
    schedule_id = get_value(payload, :schedule_id)

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(schedule_id) or schedule_id == "" ->
        {:error, {:invalid_envelope, :missing_schedule_id}}

      aggregate_id != ForemanServer.Aggregates.Schedule.stream_id(project_id, schedule_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: "inbox.send", aggregate_id: aggregate_id, payload: payload}) do
    # normalize_operator_envelope/1 normalizes envelope-level keys but leaves
    # payload keys unconverted; after it runs the caller must pass atom keys.
    run_id = Map.get(payload, :run_id)
    message_id = Map.get(payload, :message_id)
    body = Map.get(payload, :body)

    cond do
      not is_binary(run_id) or String.trim(run_id) == "" ->
        {:error, {:invalid_envelope, :missing_run_id}}

      not is_binary(message_id) or String.trim(message_id) == "" ->
        {:error, {:invalid_envelope, :missing_message_id}}

      not is_binary(body) or String.trim(body) == "" ->
        {:error, {:invalid_envelope, :missing_body}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("inbox", run_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in ["thread.resolve", "thread.reopen"] do
    thread_id = get_value(payload, :thread_id)

    cond do
      not is_binary(thread_id) or String.trim(thread_id) == "" ->
        {:error, {:invalid_envelope, :missing_thread_id}}

      not is_binary(aggregate_id) or aggregate_id != stream_id("thread", thread_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  defp validate_aggregate_id(%{type: type, aggregate_id: aggregate_id, payload: payload})
       when type in ["coordinator.message", "coordinator.restart"] do
    project_id = get_value(payload, :project_id)

    cond do
      not is_binary(project_id) or String.trim(project_id) == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not is_binary(aggregate_id) or aggregate_id != stream_id("coordinator", project_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        case ProjectionStore.project_projection(project_id) do
          nil -> {:error, {:project_not_found, project_id}}
          %{archived?: true} -> {:error, {:project_archived, project_id}}
          _ -> :ok
        end
    end
  end

  defp validate_aggregate_id(%{
         type: "run.report_stall",
         aggregate_id: aggregate_id,
         payload: payload
       }) do
    run_id = get_value(payload, :run_id) || get_value(payload, "run_id")

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, {:invalid_envelope, :missing_run_id}}

      not is_binary(aggregate_id) or aggregate_id == "" ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      aggregate_id != stream_id("run", run_id) ->
        {:error, {:invalid_envelope, :aggregate_id_mismatch}}

      true ->
        :ok
    end
  end

  # Approval is the transition that triggers dispatch, so it is the only place a
  # declared dependency can still change the outcome. `task.create` accepted
  # `dependencies`, the aggregate stored them, and `TaskCreated` carried them —
  # but `Task.require_dispatchable/1` reads only `status`, `run_id` and
  # `approval_id`, so a task declaring dependencies dispatched immediately
  # regardless of whether any of them had finished. The field was inert for its
  # entire life while reading as a working feature.
  #
  # The guard lives here rather than in the aggregate because it is inherently
  # cross-aggregate: `Task` can only see its OWN state, and asking it about other
  # tasks would either break the aggregate boundary or require replaying foreign
  # streams. `ProjectionStore` is the read model built for exactly this, and the
  # `task.create` clause above already reads `project_projection/1` the same way.
  #
  # Deliberately NOT a dependency DAG: no ordering, no cycle detection, no
  # automatic dispatch when the last dependency closes. This refuses an approval
  # that cannot honour its own declaration, and nothing more. An operator
  # re-approves once the dependencies are closed.
  #
  # An idempotent approval RETRY bypasses the guard entirely. The module
  # docstring promises a re-sent `command_id` succeeds "even if the assets have
  # since changed", and `enrich_operator_command/1` honours that by rebuilding
  # the original payload from the projection when `approval_id == command_id`.
  # A dependency's status is one of those assets: approve while a dependency is
  # `closed`, let it be `task.retry`'d back to `open`, then re-send the original
  # command after a network failure, and a guard that ran first would answer
  # `:task_dependencies_unsatisfied` where the operator had already been told
  # the approval succeeded. Validating here cannot re-decide a committed
  # approval — the dispatch is deduplicated by `command_id` downstream and
  # emits no second event — so refusing would report a failure that did not
  # happen. The guard governs NEW approvals only.
  defp require_dependencies_satisfied(task, command) do
    if Map.get(task, :approval_id) == Map.get(command, :command_id) do
      :ok
    else
      case Map.get(task, :dependencies) do
        nil ->
          :ok

        dependency_ids when is_list(dependency_ids) ->
          case unsatisfied_dependencies(dependency_ids) do
            [] -> :ok
            unsatisfied -> {:error, {:task_dependencies_unsatisfied, unsatisfied}}
          end

        malformed ->
          # `task.create` now refuses a non-list, but events written before that
          # validation existed are already in the store, and a read model cannot
          # raise on replay — `ProjectionStore.init/1` rebuilds from the event
          # log, so raising here would turn one bad historical event into a boot
          # failure for the whole application (the `WorkerStdout` lesson in
          # AGENTS.md, Durable Run Logs). Refusing the APPROVAL instead keeps the
          # blast radius at the one task and still cannot dispatch unchecked.
          {:error, {:task_dependencies_malformed, malformed}}
      end
    end
  end

  # Absent is a valid declaration; present-but-not-a-list is not. Deliberately
  # not `is_list(x) or is_nil(x)` folded into a default — see the §5.4b note at
  # the `task.create` clause on why `|| []` is the wrong shape here.
  defp valid_dependencies?(nil), do: true
  defp valid_dependencies?(value), do: is_list(value)

  # Each unsatisfied dependency is reported with WHY, because "absent" and
  # "present but unfinished" need different operator actions (AGENTS.md §5.3):
  # a missing id is a typo or a task never created, while `in_progress` just
  # means wait. `closed` is the only success status — `failed` is terminal but
  # did not produce the work this task depends on, so approving on it would
  # dispatch against a dependency that never delivered.
  defp unsatisfied_dependencies(dependency_ids) do
    dependency_ids
    |> Enum.reduce([], fn dependency_id, acc ->
      # A malformed id is reported, never skipped. Dropping it would make
      # `dependencies: [nil]` approve as though nothing were declared — the same
      # silent-inertness class this whole guard exists to close.
      if is_binary(dependency_id) and dependency_id != "" do
        case ProjectionStore.task_projection(dependency_id) do
          nil -> [{dependency_id, :not_found} | acc]
          %{status: "closed"} -> acc
          %{status: status} -> [{dependency_id, status} | acc]
        end
      else
        [{dependency_id, :malformed} | acc]
      end
    end)
    |> Enum.reverse()
  end

  @reserved_approval_fields ~w(approval_id approved_at run_id workflow_snapshot)a
  defp reserved_approval_field?(payload) do
    Enum.any?(@reserved_approval_fields, fn key ->
      get_value(payload, key) not in [nil, ""]
    end)
  end

  # Project the trusted `workflow_type` / `task_type` from the task
  # projection into the payload. Projection wins over any operator
  # value because the operator's authority is task creation, not task
  # reclassification. Used by `enrich_approval_via_workflow/2` so
  # `Approval.prepare/2` selects the manifest the task was registered
  # for rather than whatever the operator happens to send at approval.
  defp maybe_put_from_projection(payload, projection, key) do
    case Map.get(projection, key) do
      nil -> payload
      value -> Map.put(payload, key, value)
    end
  end

  # Canonical stream ID for a domain entity. Mirrors the convention used by
  # `Aggregate.Aggregator` and the existing actor tests (`run:abc`,
  # `task:abc`, `project:abc`). Any caller that supplies an `aggregate_id`
  # not matching `prefix:id` is rejected before dispatch.
  defp stream_id(prefix, id) when is_binary(prefix) and is_binary(id),
    do: prefix <> ":" <> id

  defp enrich_operator_command(%{type: "task.approve"} = command) do
    task_id = get_value(command.payload, :task_id) || get_value(command.payload, "task_id")

    case ProjectionStore.task_projection(task_id) do
      nil ->
        {:error, {:task_not_found, task_id}}

      task when is_map(task) ->
        approval_id = Map.get(task, :approval_id)
        # Idempotent retry: rebuild the original enriched payload from
        # the projection so the operator can re-send the same command_id
        # even after workflow assets have changed.
        if approval_id == Map.get(command, :command_id) do
          rebuilt_payload = rebuild_approval_payload(task, command.payload)
          {:ok, %{command | payload: rebuilt_payload}}
        else
          enrich_approval_via_workflow(command, task)
        end

      _ ->
        enrich_approval_via_workflow(command, %{})
    end
  end

  defp enrich_operator_command(%{type: "task.create"} = command) do
    enriched =
      command.payload
      |> Map.put_new(:status, "open")
      |> Map.put_new(:dependencies, [])
      |> Map.put_new(:priority, 0)
      |> Map.put_new(:source, nil)
      |> Map.put_new(:external_link, nil)
      |> Map.put_new(:dedupe_key, nil)
      |> Map.put_new(:integration_event_type, nil)
      |> Map.put_new(:planning_run_id, nil)
      |> Map.put_new(:planning_kind, nil)
      |> Map.put_new(:planning_phase_id, nil)
      |> Map.put_new(:trace_event_id, nil)

    {:ok, %{command | payload: enriched}}
  end

  defp enrich_operator_command(%{type: "task.retry"} = command) do
    task_id =
      get_value(command.payload, :task_id) || get_value(command.payload, "task_id")

    cond do
      not is_binary(task_id) or task_id == "" ->
        {:error, {:invalid_envelope, :missing_task_id}}

      true ->
        enrich_task_retry_with_bound_run(command, task_id)
    end
  end

  defp enrich_operator_command(%{type: "project.adopt", payload: payload} = command) do
    with {:ok, enriched} <- ForemanServer.Projects.Adoption.resolve(payload) do
      {:ok, %{command | payload: enriched}}
    end
  end

  # `question.answer`: `at` is server-stamped (no back-dating) and `answered_by`
  # defaults to "operator".
  defp enrich_operator_command(%{type: type} = command) when type in @question_operator_types do
    payload =
      command.payload
      |> Map.put(:at, DateTime.utc_now() |> DateTime.to_iso8601())
      |> Map.put_new(:answered_by, "operator")

    {:ok, %{command | payload: payload}}
  end

  # `decided_at` is stamped here, never taken from the client (no back-dating a
  # decision); `decided_by` defaults to "operator" so the audit trail is never blank.
  defp enrich_operator_command(%{type: type} = command) when type in @approval_operator_types do
    payload =
      command.payload
      |> Map.put(:decided_at, DateTime.utc_now() |> DateTime.to_iso8601())
      |> Map.put_new(:decided_by, "operator")

    {:ok, %{command | payload: payload}}
  end

  # The note of a PR fix is the operator's own words and can paste a secret. The aggregate is
  # pure and cannot read the secret store, so the project's secret VALUES are redacted here,
  # before the command reaches it (the question surface does the same). This is the one
  # operator path (HTTP, CLI, MCP and the workspace all arrive here); a system-authored fix
  # (`dispatch_system/2`, the auto-fix) carries no note. The project is the run's: a note on
  # a run that has no projection cannot be redacted, so it is refused (the aggregate would
  # refuse the run too), never stored as typed.
  @pr_fix_types ForemanServer.Aggregates.Run.PrWatch.fix_types()

  defp enrich_operator_command(%{type: type, payload: payload} = command)
       when type in @pr_fix_types do
    case get_value(payload, :note) do
      note when is_binary(note) ->
        run_id = get_value(payload, :run_id)

        case ProjectionStore.run(run_id) do
          %{project_id: project_id} when is_binary(project_id) ->
            redacted = ForemanServer.Coordinator.Redact.text(project_id, note)
            {:ok, %{command | payload: Map.put(payload, :note, redacted)}}

          _unknown_run ->
            {:error, {:not_found, :run, run_id}}
        end

      _no_note_or_invalid ->
        {:ok, command}
    end
  end

  # Secrets pasted into the coordinator conversation never reach the event log.
  defp enrich_operator_command(%{type: "coordinator.message", payload: payload} = command) do
    project_id = get_value(payload, :project_id)
    text = get_value(payload, :text)

    if is_binary(project_id) and is_binary(text) do
      redacted = ForemanServer.Coordinator.Redact.text(project_id, text)
      {:ok, %{command | payload: Map.put(payload, :text, redacted)}}
    else
      {:ok, command}
    end
  end

  # Schedule timestamps are stamped here, never taken from the client: the
  # aggregate is pure and reads `at` from the payload, so a client-supplied
  # `at` would let an operator back-date a schedule's anchor.
  defp enrich_operator_command(%{type: type} = command) when type in @schedule_operator_types do
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    {:ok, %{command | payload: Map.put(command.payload, :at, at)}}
  end

  defp enrich_operator_command(command), do: {:ok, command}
  # `task.retry` is the unconditional operator remediation path. It MUST
  # only commit when the task is bound to a run that is currently
  # terminal — so we look up the bound run projection through the
  # gateway (single trusted boundary), refuse to enrich otherwise, and
  # attach the terminal evidence to the payload. The aggregate then
  # validates that the attached `acknowledged_run_id` matches its own
  # currently-bound run before emitting `TaskRetried`. The one run that
  # has no projection to read is a run cancelled while it waited for a slot
  # (it never started): the acknowledgement its task recorded then is the
  # evidence.
  #
  # The Dispatcher subscriber path (run.cancel → task.run_terminated)
  # remains in place for newly observed terminal events; the aggregate
  # also accepts that path. Both paths converge on the same payload
  # shape, so the aggregate needs only one precondition:
  # `payload.acknowledged_run_id == state.run_id`.
  defp enrich_task_retry_with_bound_run(command, task_id) do
    task = ProjectionStore.task_projection(task_id)

    cond do
      task == nil ->
        {:error, {:task_not_found, task_id}}

      true ->
        enrich_task_retry_with_run_projection(command, task)
    end
  end

  defp enrich_task_retry_with_run_projection(command, task) do
    bound_run_id = Map.get(task, :run_id)

    cond do
      not is_binary(bound_run_id) or bound_run_id == "" ->
        {:error, {:missing_or_invalid, :run_id}}

      true ->
        run = ProjectionStore.run(bound_run_id)

        cond do
          run == nil and Map.get(task, :acknowledged_run_id) == bound_run_id ->
            attach_retry_evidence(command, %{
              run_id: bound_run_id,
              failure_reason: Map.get(task, :run_terminal_reason)
            })

          run == nil ->
            {:error, {:run_not_found, bound_run_id}}

          Map.get(run, :task_id) != Map.get(task, :task_id) ->
            {:error,
             {:run_task_binding_drift, bound_run_id, Map.get(run, :task_id),
              Map.get(task, :task_id)}}

          Map.get(run, :terminal?) != true ->
            {:error, {:run_not_terminal, Map.get(run, :status)}}

          true ->
            attach_retry_evidence(command, run)
        end
    end
  end

  defp attach_retry_evidence(command, run) do
    acknowledged_at =
      case Map.get(run, :last_event_at_ms) do
        ms when is_integer(ms) ->
          DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()

        _ ->
          DateTime.utc_now() |> DateTime.to_iso8601()
      end

    enriched_payload =
      command.payload
      |> Map.put(:acknowledged_run_id, Map.get(run, :run_id))
      |> Map.put(:acknowledged_at, acknowledged_at)
      |> Map.put(:run_terminal_reason, Map.get(run, :failure_reason))

    {:ok, %{command | payload: enriched_payload}}
  end

  defp enrich_approval_via_workflow(
         %{command_id: command_id, payload: payload} = command,
         task_projection
       ) do
    approval_id = command_id
    approved_at = DateTime.utc_now() |> DateTime.to_iso8601()

    # workflow_type and task_type are read from the task projection
    # (single source of truth); an operator-supplied value is ignored
    # so a client cannot route approval to a workflow the task was
    # never registered for. workflow_type is copied first so
    # `Approval.prepare/2`'s `workflow_type || task_type` precedence
    # selects the implement-trd / implement-trd-beads manifest when
    # the task was registered with one, even if task_type is something
    # generic like "implement".
    payload_with_type =
      payload
      |> maybe_put_from_projection(task_projection, :workflow_type)
      |> maybe_put_from_projection(task_projection, :task_type)
      |> maybe_put_from_projection(task_projection, :prompt)

    with {:ok, prepared} <-
           Approval.prepare(payload_with_type, approval_id: approval_id),
         {:ok, snapshot} <- freeze_implementation_context(task_projection, prepared),
         rendered_snapshot = render_strict_fields(snapshot),
         :ok <- assert_implementation_placeholders_resolved(rendered_snapshot) do
      enriched_payload =
        payload
        |> Map.put(:approval_id, prepared.approval_id)
        |> Map.put(:run_id, prepared.run_id)
        |> Map.put(:workflow_snapshot, rendered_snapshot)
        |> Map.put(:approved_at, approved_at)
        |> Map.put(:workflow_name, prepared.workflow_name)
        |> Map.put(:workflow_digest, prepared.workflow_digest)

      {:ok, %{command | payload: enriched_payload}}
    end
  end

  # For tasks registered with a workflow that requires a frozen
  # implementation context (`implement-trd` or `implement-trd-beads`),
  # build the context from the trusted task projection and persist it
  # inside `workflow_snapshot.implementation`. The nested map is the
  # authoritative store; it is replayed via `TaskApproved` and read
  # back on idempotent re-approval.
  #
  # All other tasks keep their existing approval contract; the
  # implementation context is unbuilt and `workflow_snapshot` is passed
  # through unchanged.
  defp freeze_implementation_context(task_projection, prepared) do
    workflow_type = get_value(task_projection, :workflow_type)

    if workflow_type in ["implement-trd", "implement-trd-beads"] do
      build =
        ImplementationContext.build(%{
          project_id: get_value(task_projection, :project_id),
          workflow_type: workflow_type,
          trd_path: get_value(task_projection, :trd_path),
          external_id: get_value(task_projection, :external_id)
        })

      with {:ok, context} <- build do
        {:ok,
         Map.put(
           prepared.workflow_snapshot || %{},
           "implementation",
           ImplementationContext.to_payload(context)
         )}
      end
    else
      {:ok, prepared.workflow_snapshot || %{}}
    end
  end

  # Strict approval rendering per TRD Decision 11.
  #
  # Materialize the snapshot's `phases[*].command` and the workflow-level
  # `worktree.base` from the frozen implementation context so the human review
  # surfaces the exact command and base ref that Foreman will execute. Branch
  # and path retain runtime placeholders (`{run_id}`) until run IDs exist; those
  # are resolved at execution time by `RunExecutor`.
  #
  # `worktree.base` moved with the block itself: it used to be rendered per
  # phase (`phases[*].worktree.base`) because each phase declared its own
  # worktree. A run has exactly one worktree, so there is one base to freeze.
  #
  # Only the `implement-trd` and `implement-trd-beads` workflows carry
  # the `implementation` overlay. All other workflows pass through
  # unchanged because their command strings have no placeholders to
  # substitute.
  #
  # The `TaskApproved` event payload is JSON-encoded for EventStore
  # persistence, so the canonical persisted form is string-keyed. The
  # snapshot also carries atom-keyed duplicates for in-process use
  # (`Catalog.resolve_workflow/3` seeds atom keys on top of the
  # YAML-parsed string keys; `Map.merge` in
  # `Approval.resolve_workflow_snapshot/2` preserves both). If we
  # rendered both key types, the resulting JSON would carry two
  # entries per field (e.g. `{"command": "...", "command": "..."}`),
  # which is invalid JSON and silently drops one entry per encoder.
  # We therefore write the canonical string key and delete the atom
  # twin. Consumers like `RunExecutor` that read atom keys must be
  # updated to read string keys (or accept both) — see the regression
  # test in `command_gateway_test.exs`.
  def render_strict_fields(snapshot) when is_map(snapshot) do
    impl = get_value(snapshot, "implementation")
    input = normalize_input_for_render(get_value(snapshot, "input"))

    cond do
      is_map(impl) and impl != %{} ->
        snapshot
        |> render_phases(impl, input)
        |> render_worktree_base(impl)

      is_map(input) and input != %{} ->
        render_phases(snapshot, nil, input)

      true ->
        snapshot
    end
  end

  defp render_phases(snapshot, impl, input) do
    phases = get_value(snapshot, "phases") || get_value(snapshot, :phases) || []
    rendered = Enum.map(phases, fn phase -> render_command(phase, impl, input) end)
    put_canonical(snapshot, "phases", :phases, rendered)
  end

  # Derive `input.prompt_argument` as JSON-encoded `input.prompt` so the
  # command template can safely embed the prompt as a single quoted
  # argument (TRD-020).  When `prompt_argument` is already present it is
  # preserved verbatim.
  defp normalize_input_for_render(input) when is_map(input) do
    prompt = get_value(input, "prompt")

    if is_binary(prompt) and get_value(input, "prompt_argument") == nil do
      Map.put(input, "prompt_argument", Jason.encode!(prompt))
    else
      input
    end
  end

  defp normalize_input_for_render(input), do: input

  def render_command(phase, impl, input) do
    template = get_value(phase, "command") || get_value(phase, :command)

    case template do
      value when is_binary(value) ->
        rendered =
          value
          |> substitute(
            "{{input.prompt}}",
            input && get_value(input, "prompt")
          )
          |> substitute(
            "{{input.prompt_argument}}",
            input && get_value(input, "prompt_argument")
          )
          |> substitute(
            "{{implementation.trd_path_argument}}",
            impl && get_value(impl, "trd_path_argument")
          )
          |> substitute(
            "{{implementation.bead_id}}",
            impl && get_value(impl, "bead_id")
          )
          |> substitute(
            "{{implementation.source_revision}}",
            impl && get_value(impl, "source_revision")
          )

        put_canonical(phase, "command", :command, rendered)

      _ ->
        phase
    end
  end

  # An `{{implementation.*}}` placeholder resolves at approval or never:
  # `RunExecutor`'s runtime renderer has no `implementation` assigns, so a
  # placeholder that reaches it becomes an empty quoted argument. For
  # `implement-trd-beads` that is a blank epic id handed to
  # `ensemble-beads-build`, which reads it as a slug pattern and may build an
  # unrelated epic. Refuse with a named error instead (PRD-2026-72f477ca AC-003-2).
  defp assert_implementation_placeholders_resolved(snapshot) do
    unresolved =
      (get_value(snapshot, "phases") || get_value(snapshot, :phases) || [])
      |> Enum.flat_map(fn phase ->
        case get_value(phase, "command") || get_value(phase, :command) do
          command when is_binary(command) ->
            ~r/\{\{\s*implementation\.[A-Za-z0-9_]+\s*\}\}/
            |> Regex.scan(command)
            |> List.flatten()

          _no_command ->
            []
        end
      end)
      |> Enum.uniq()

    case unresolved do
      [] -> :ok
      placeholders -> {:error, {:implementation_placeholder_unresolved, placeholders}}
    end
  end

  # Freezes the workflow-level `worktree.base`. The block is read off the
  # snapshot, beside `phases`.
  defp render_worktree_base(snapshot, impl) do
    case get_value(snapshot, "worktree") || get_value(snapshot, :worktree) do
      block when is_map(block) ->
        case get_value(block, "base") || get_value(block, :base) do
          value when is_binary(value) ->
            rendered =
              substitute(
                value,
                "{{implementation.source_revision}}",
                get_value(impl, "source_revision")
              )

            rendered_block = put_canonical(block, "base", :base, rendered)
            put_canonical(snapshot, "worktree", :worktree, rendered_block)

          _ ->
            snapshot
        end

      _ ->
        snapshot
    end
  end

  # Write `value` under `string_key` and delete the same-name atom
  # twin so that JSON encoding cannot produce duplicate fields.
  # `delete_only_existing` ensures we don't add `nil` keys; if the
  # atom twin is absent we leave the map alone.
  defp put_canonical(map, string_key, atom_key, value) do
    map
    |> maybe_delete_key(atom_key)
    |> Map.put(string_key, value)
  end

  defp maybe_delete_key(map, key) do
    case Map.fetch(map, key) do
      {:ok, _} -> Map.delete(map, key)
      :error -> map
    end
  end

  defp substitute(string, placeholder, value) when is_binary(string) and is_binary(placeholder) do
    case value do
      nil -> string
      "" -> string
      v when is_binary(v) -> String.replace(string, placeholder, v)
    end
  end

  # Pre-validation step for operator commands.
  #
  # For `task.create` with no `aggregate_id` (no-id flow): calls the configured
  # task provider to create the backend issue, then sets `payload.task_id`,
  # `payload.external_id`, and `aggregate_id` to the returned `Issue.id`.
  # The `gateway_resolved?` marker allows `validate_aggregate_id` to permit
  # this gateway-set `external_id` while still rejecting client-supplied values.
  #
  # All other commands pass through unchanged.
  defp prepare_operator_command(%{type: "task.create", aggregate_id: nil} = command) do
    payload = command.payload
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      Map.get(payload, :external_id) != nil ->
        {:error, :external_id_not_allowed_via_operator}

      true ->
        project = ProjectionStore.project_projection(project_id)

        cond do
          project == nil ->
            {:error, {:project_not_found, project_id}}

          Map.get(project, :archived?) == true ->
            {:error, {:project_archived, project_id}}

          Map.get(project, :status) == "paused" ->
            {:error, {:project_paused, project_id}}

          true ->
            with {:ok, provider} <- Registry.route(:create, %{project_id: project_id}) do
              attrs = %{
                task_id: command.command_id,
                command_id: command.command_id,
                title: get_value(payload, :title),
                description: get_value(payload, :description),
                priority: get_value(payload, :priority) || 0,
                task_type: get_value(payload, :task_type) || get_value(payload, :type),
                dedupe_key:
                  case get_value(payload, :dedupe_key) do
                    k when is_binary(k) and k != "" -> k
                    _ -> command.command_id
                  end
              }

              case provider.create(project_id, attrs) do
                {:ok, %{id: issue_id}} when is_binary(issue_id) ->
                  enriched_payload =
                    payload
                    |> Map.put(:task_id, issue_id)
                    |> Map.put(:external_id, issue_id)
                    |> Map.put(:gateway_resolved_external_id?, true)

                  {:ok, %{command | aggregate_id: "task:#{issue_id}", payload: enriched_payload}}

                {:error, reason} ->
                  {:error, reason}
              end
            end
        end
    end
  end

  defp prepare_operator_command(%{type: "schedule.create", aggregate_id: nil} = command) do
    payload = command.payload
    project_id = get_value(payload, :project_id)
    supplied = get_value(payload, :schedule_id)

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, {:invalid_envelope, :missing_project_id}}

      not (is_nil(supplied) or (is_binary(supplied) and supplied != "")) ->
        {:error, {:invalid_envelope, :missing_schedule_id}}

      true ->
        schedule_id = supplied || generate_schedule_id()

        {:ok,
         %{
           command
           | aggregate_id: ForemanServer.Aggregates.Schedule.stream_id(project_id, schedule_id),
             payload: Map.put(payload, :schedule_id, schedule_id)
         }}
    end
  end

  defp prepare_operator_command(command), do: {:ok, command}

  defp generate_schedule_id,
    do: "sch-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  defp dispatch_and_emit_project_telemetry(command, timeout) do
    started_at = System.monotonic_time()
    result = CommandRouter.dispatch(command, timeout)
    emit_project_telemetry(command, result, started_at)
    result
  end

  defp emit_project_telemetry(command, result, started_at) do
    case project_telemetry_fun(get_value(command, :type) || get_value(command, "type")) do
      nil ->
        :ok

      telemetry_fun ->
        metadata =
          %{
            project_id: project_id(command),
            outcome: telemetry_outcome(result)
          }
          |> maybe_put_project_error_metadata(result)

        apply(Telemetry, telemetry_fun, [duration_ms_since(started_at), metadata])
    end
  end

  defp project_telemetry_fun("project.register"), do: :project_register
  defp project_telemetry_fun("project.update"), do: :project_update
  defp project_telemetry_fun("project.archive"), do: :project_archive
  defp project_telemetry_fun(_), do: nil

  defp project_id(command) do
    payload = get_value(command, :payload) || get_value(command, "payload") || %{}

    case get_value(payload, :project_id) || get_value(payload, "project_id") do
      project_id when is_binary(project_id) and project_id != "" ->
        project_id

      _ ->
        project_id_from_aggregate_id(
          get_value(command, :aggregate_id) || get_value(command, "aggregate_id")
        )
    end
  end

  defp project_id_from_aggregate_id("project:" <> project_id), do: project_id
  defp project_id_from_aggregate_id(_), do: nil

  defp telemetry_outcome({:ok, _}), do: :ok
  defp telemetry_outcome({:error, _}), do: :error
  defp telemetry_outcome({:error, _, _}), do: :error

  defp maybe_put_project_error_metadata(metadata, {:ok, _}), do: metadata

  defp maybe_put_project_error_metadata(metadata, {:error, reason}) do
    Map.merge(metadata, project_error_metadata(reason))
  end

  defp maybe_put_project_error_metadata(metadata, {:error, reason, detail}) do
    Map.merge(metadata, project_error_metadata({reason, detail}))
  end

  defp project_error_metadata({:already_exists, :project, _}) do
    %{code: "already_exists", retryable: false}
  end

  defp project_error_metadata({:project_has_active_runs, _run_ids}) do
    %{code: "project_has_active_runs", retryable: false}
  end

  defp project_error_metadata({:wrong_expected_version, _current_version}) do
    %{code: "version_conflict", retryable: false}
  end

  defp project_error_metadata(:project_not_found),
    do: %{code: "project_not_found", retryable: false}

  defp project_error_metadata({:project_not_found, _}),
    do: %{code: "project_not_found", retryable: false}

  defp project_error_metadata(:project_archived),
    do: %{code: "project_archived", retryable: false}

  # The actor did not answer in time: the outcome is unknown, and repeating the command (same
  # `command_id`) is safe, so a caller may retry it.
  defp project_error_metadata(%CommandTimeout{}),
    do: %{code: "command_timeout", retryable: true}

  defp project_error_metadata({code, _detail}) when is_atom(code) do
    %{code: Atom.to_string(code), retryable: false}
  end

  defp project_error_metadata({code, _, _}) when is_atom(code) do
    %{code: Atom.to_string(code), retryable: false}
  end

  defp project_error_metadata(code) when is_atom(code) do
    %{code: Atom.to_string(code), retryable: false}
  end

  defp project_error_metadata(_), do: %{code: "unknown_error", retryable: false}

  defp duration_ms_since(started_at) do
    System.convert_time_unit(System.monotonic_time() - started_at, :native, :millisecond)
  end

  defp rebuild_approval_payload(task, original_payload) do
    approved_by =
      get_value(original_payload, :approved_by) || get_value(original_payload, "approved_by")

    snapshot = Map.get(task, :workflow_snapshot) || %{}
    run_id = Map.get(task, :run_id)

    base = %{
      task_id: get_value(original_payload, :task_id) || get_value(original_payload, "task_id"),
      approved_by: approved_by,
      approval_id: task.approval_id,
      approved_at: Map.get(task, :approved_at),
      run_id: run_id,
      workflow_snapshot: snapshot
    }

    Enum.reduce(base, %{}, fn {k, v}, acc ->
      if is_nil(v), do: acc, else: Map.put(acc, k, v)
    end)
  end

  # `auto_approve` lets an ad-hoc `task.create` caller dispatch in one
  # round trip: on a successful create, immediately issue the matching
  # `task.approve` and return ITS result to the original caller, so the
  # HTTP response carries `approval_id`/`run_id` the same way `work.submit`
  # did. The approval command_id is derived from the create command_id so a
  # retried `task.create` cannot mint a second approval — the existing
  # idempotent-retry branch in `enrich_operator_command/1` keys on
  # `approval_id == command_id` and rebuilds instead of re-approving.
  # `auto_approve` itself is never forwarded past this function: `task.create`
  # builds its `TaskCreated` payload explicitly field-by-field and ignores it.
  defp maybe_auto_approve(
         %{type: "task.create", command_id: command_id, payload: payload},
         create_result,
         timeout
       ) do
    if truthy?(get_value(payload, :auto_approve)) do
      task_id = get_value(payload, :task_id) || get_value(payload, "task_id")

      approved_by =
        case get_value(payload, :approved_by) do
          value when is_binary(value) and value != "" -> value
          _ -> "auto_approve"
        end

      approve_command = %{
        command_id: "#{command_id}:auto-approve",
        type: "task.approve",
        aggregate_id: "task:#{task_id}",
        payload: %{task_id: task_id, approved_by: approved_by}
      }

      dispatch_operator(approve_command, Caller.operator(), timeout)
    else
      create_result
    end
  end

  defp maybe_auto_approve(_command, result, _timeout), do: result

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(_), do: false

  # Public payload keys (operator commands) must be limited to a known
  # set per type. Atomize only those keys, leave unknown values alone.
  defp normalize_payload_keys(payload) when is_map(payload) do
    Enum.reduce(payload, %{}, fn {k, v}, acc ->
      atom_key =
        case k do
          atom when is_atom(atom) -> atom
          binary when is_binary(binary) -> safe_to_existing_atom(binary)
          _ -> k
        end

      Map.put(acc, atom_key, v)
    end)
  end

  defp safe_to_existing_atom("") do
    ""
  end

  defp safe_to_existing_atom(binary) when is_binary(binary) do
    String.to_existing_atom(binary)
  rescue
    ArgumentError -> binary
  end

  defp get_value(map, key) when is_map(map), do: Map.get(map, key)
end
