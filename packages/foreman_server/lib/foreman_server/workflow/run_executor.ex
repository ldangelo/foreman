defmodule ForemanServer.Workflow.RunExecutor do
  @moduledoc """
  Per-run executor.

  Holds the in-memory run state (task projection, phase specs, completed
  phase indices, plan context, the run's worktree) and drives the run:

    1. Claim the task through the configured task provider when the project
       has `task_provider` config.
    2. Compile the manifest's phases into one `ForemanServer.Exec.Program`
       (`ForemanServer.Workflow.Lowering`) and run it on
       `ForemanServer.Exec.Engine`, the same engine Jobsite scripts use.
       `ForemanServer.Workflow.JobsiteObserver` threads this executor's own
       state through the engine and calls the phase hooks below —
       `phase_begin/3` (`PhaseStarted` + the run's worktree),
       `phase_launch/4` (the agent dispatch the
       `ForemanServer.Exec.Runners.Overwatch` runner performs),
       `ArtifactTemplate.write/5`, `enforce_required_file/4`, the commit and
       `phase_finish/5` (`PhaseCompleted`) — or `emit_phase_failure/4`
       (`PhaseFailed` + `TaskExecutionFailed`) when a phase fails.
    3. Finalize: complete the task, open the run's PR, mark the run
       completed.

  Every gateway call's result is pattern-matched explicitly with
  `dispatch_system/3` returning `{:ok, _}` or `{:error, reason}` — failures
  are logged and terminate the executor's run rather than being silently
  swallowed.

  There is no phase loop here: sequencing, the between-phase pause/cancel
  check (`RunControl.intent/1`), and resume (`resume_from`, which only
  chooses where the lowered program starts) belong to the engine and the
  lowering.
  """

  use GenServer

  alias ForemanServer.AgentRuntime
  alias ForemanServer.AgentRuntime.JidoHarness

  alias ForemanServer.AgentRuntime.JidoHarness.{
    ForkSession,
    ModelCatalog,
    ReadinessCheck,
    SkillResolver
  }

  alias ForemanServer.CommandGateway
  alias ForemanServer.Workflow.ArtifactStructure
  alias ForemanServer.Workflow.Validator
  alias ForemanServer.Workflow.BeadsTreeCompletion
  alias ForemanServer.Workflow.CheckoutGuard
  alias ForemanServer.Workflow.Catalog
  alias ForemanServer.Workflow.LiveSteer
  alias ForemanServer.RunControl
  alias ForemanServer.RunArtifacts
  alias ForemanServer.Identity
  alias ForemanServer.PrAssociate
  alias ForemanServer.PrReadySignal
  alias ForemanServer.ProjectContext
  alias ForemanServer.ProjectionStore
  alias ForemanServer.Workflow.CommitDeferral
  alias ForemanServer.Workflow.AttachBranch
  alias ForemanServer.Workflow.AutoPR
  alias ForemanServer.Workflow.PrBodyContext
  alias ForemanServer.Workflow.PhasePR
  alias ForemanServer.Workflow.PhaseSpec
  alias ForemanServer.Workflow.PlanContext
  alias ForemanServer.Workflow.PreflightFailure
  alias ForemanServer.Workflow.ModelResolution
  alias ForemanServer.Exec.Context, as: JobsiteContext
  alias ForemanServer.Exec.ExecutionProfile
  alias ForemanServer.Exec.NetworkPolicy
  alias ForemanServer.ProjectEnvironment
  alias ForemanServer.Exec.Engine, as: JobsiteEngine
  alias ForemanServer.Exec.Git, as: JobsiteGit
  alias ForemanServer.Exec.Error, as: JobsiteError
  alias ForemanServer.Exec.Runners.Overwatch, as: OverwatchRunner
  alias ForemanServer.Workflow.JobsiteObserver
  alias ForemanServer.Workflow.Lowering
  alias ForemanServer.AgentRuntime.JidoHarness.FailureCause
  alias ForemanServer.Workflow.FailureClassifier
  alias ForemanServer.TaskProviders.ProviderError
  alias ForemanServer.Workflow.WorktreeSpec
  alias ForemanServer.Agents.VfsIsolation
  alias ForemanServer.TaskProvider.Telemetry, as: TaskProviderTelemetry
  alias ForemanServer.Idempotency.Reconcilers.TaskProvider, as: TaskProviderEffect
  alias ForemanServer.TaskProvider.Registry, as: TaskProviderRegistry
  alias ForemanServer.Aggregate.Actor
  alias ForemanServer.Aggregates.BeadsDbLease
  alias ForemanServer.Aggregates.RunSlots
  alias ForemanServer.Incarnation
  alias ForemanServer.PrRisk
  alias ForemanServer.TaskProvider.StorageBinding
  alias ForemanServer.Workflow.OrphanReaper
  alias ForemanServer.Workflow.Worktree
  alias ForemanServer.Workflow.RepoPr
  alias ForemanServer.Workflow.ReviewFindings
  alias ForemanServer.Workflow.RunRepoSet
  alias ForemanServer.Workflow.RunWorktreeLayout
  require Logger

  @command_phase_inbox_progress_system_prompt """
  Foreman operator progress: when foreman_inbox_send is available, send concise run inbox notes at phase start, material milestones, blockers, and phase completion. When foreman_task_add_comment is available, also write concise task Work Log comments at the same cadence. Use the current run_id from phase context. Use only the tool; do not run `br`, open Beads SQLite, or call provider adapter internals. Do not send timer-only chatter. If either progress tool is denied, unavailable, or fails, continue the phase and mention the failed status update only if relevant. Never include prompts, credentials, secrets, large logs, or command output in messages.
  """

  @command_phase_inbox_progress_targets %{
    "prd" => MapSet.new(~w(create-prd refine-prd create-trd refine-trd implement-trd)),
    "fix" => MapSet.new(~w(fix))
  }
  @claim_lost_event [:foreman_server, :task_provider, :claim, :lost]
  @resumed_event [:foreman_server, :workflow, :run_executor, :resumed]
  # The codes a provider refuses a claim with when another actor holds the task: Beads'
  # `NOT_CLAIMABLE` and `CLAIMED_BY_OTHER`, and Kata's `CLAIMED_BY_OTHER`.
  @claim_refusal_codes ["NOT_CLAIMABLE", "CLAIMED_BY_OTHER"]
  @type state :: %{
          task: map(),
          phase_specs: [map()],
          current_phase: non_neg_integer() | nil,
          completed: [non_neg_integer()],
          phase_statuses: %{
            non_neg_integer() => :in_progress | :completed | :failed | :blocked | :skipped
          },
          status: :ready | :in_progress | :completed | :failed | :blocked | :paused | :cancelled,
          artifact_base: String.t(),
          plan_context: map() | nil,
          resume_from: non_neg_integer(),
          resuming?: boolean(),
          project_settings: ForemanServer.ProjectSettings.t() | nil,
          skill_verdicts: %{pos_integer() => SkillResolver.verdict()}
        }
  @spec start_link(String.t(), map(), keyword()) :: GenServer.on_start()
  def start_link(run_id, task_projection, opts \\ []) do
    GenServer.start_link(
      __MODULE__,
      {run_id, task_projection, opts},
      name: via_tuple(run_id)
    )
  end

  @spec pid_for(String.t()) :: pid() | nil
  def pid_for(run_id) do
    case Registry.lookup(ForemanServer.RunExecutorRegistry, run_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # `BeadsDbLease.with_lease/4` raises `ReleaseError` when its actor does not answer the release of
  # a call that was made: it does not report a call that may still hold the lease as a success.
  # The provider contract of `claim/4` and `complete/5` is a result tuple, so that is returned to
  # the run as the failure it is. The raise used to kill the executor instead, leaving its run
  # `in_progress` for a boot replay to call the same lease again.
  @spec claim(String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, term()} | {:error, term()}
  def claim(project_id, task_id, actor, run_id)
      when is_binary(project_id) and project_id != "" and is_binary(task_id) and task_id != "" and
             is_binary(run_id) and run_id != "" do
    with {:ok, provider_module, project_config} <- resolve_provider(project_id, :claim, run_id),
         result <-
           TaskProviderEffect.run(
             run_id,
             project_id,
             :claim,
             task_id,
             fn -> provider_module.claim(task_id, actor, project_config) end,
             %{actor: if(is_binary(actor), do: actor)}
           ) do
      maybe_retry_lost_claim(result, provider_module, project_config, task_id, actor)
    end
  rescue
    error in BeadsDbLease.ReleaseError -> {:error, error}
  end

  def claim(_project_id, _task_id, _actor, _run_id), do: {:error, :invalid_claim}

  # `commit_sha` is the newest commit the run itself made (`completion_commit_sha/1`), or `nil` when
  # it made none. It rides in the completion token only when there is one: a provider that needs
  # proof of the work (Kata refuses a `--done` close without any) finds the key absent, never
  # empty, and falls back to the artifact path.
  @spec complete(String.t(), String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, term()} | {:error, term()}
  def complete(project_id, task_id, run_id, artifact_path, commit_sha \\ nil)

  def complete(project_id, task_id, run_id, artifact_path, commit_sha)
      when is_binary(project_id) and project_id != "" and is_binary(task_id) and task_id != "" and
             is_binary(run_id) and run_id != "" and
             (is_nil(commit_sha) or (is_binary(commit_sha) and commit_sha != "")) do
    with {:ok, provider_module, project_config} <- resolve_provider(project_id, :close, run_id) do
      TaskProviderEffect.run(run_id, project_id, :complete, task_id, fn ->
        provider_module.complete(
          task_id,
          completion_token(run_id, artifact_path, commit_sha),
          project_config
        )
      end)
    end
  rescue
    error in BeadsDbLease.ReleaseError -> {:error, error}
  end

  def complete(_project_id, _task_id, _run_id, _artifact_path, _commit_sha),
    do: {:error, :invalid_completion}

  @spec fail(String.t(), String.t(), String.t(), term()) :: {:ok, term()} | {:error, term()}
  def fail(project_id, task_id, run_id, reason)
      when is_binary(project_id) and project_id != "" and is_binary(task_id) and task_id != "" and
             is_binary(run_id) and run_id != "" do
    with {:ok, provider_module, project_config} <- resolve_provider(project_id, :reopen, run_id) do
      provider_module.fail(task_id, build_failure_token(run_id, reason), project_config)
    end
  end

  def fail(_project_id, _task_id, _run_id, _reason), do: {:error, :invalid_failure}

  # A cancelled run's executor stops without handing back the issue it claimed: none of its cancel
  # exits calls the provider's `fail`. The issue stays `in_progress`, the next boot's
  # `BootReconciliation` reopens it as an orphan, and `BeadsWatcher` reads that reopen as the
  # operator's retry, so the cancelled task runs again unasked (foreman-gxxd5). This is the cancel's
  # counterpart of `attempt_task_fail/4`: the same provider `fail` (Beads: `blocked`) under the same
  # key, so a run whose phase already failed and was then cancelled does not repeat it, and only the
  # operator's re-open retries the task.
  #
  # `BootReconciliation` calls it once the cancel's acknowledgement has settled `task`, from a
  # process of its own: the call goes through the provider and takes as long as a `br` call under
  # the Beads lease. Gated like the executor's own calls: an ad-hoc task, or a project without a
  # provider, is `:untracked`; an issue the run does not hold (it never claimed it, or its
  # completion or failure already handed it back) is `:not_held`.
  @spec fail_cancelled(map(), String.t()) ::
          :untracked | :not_held | {:ok, term()} | {:error, term()}
  def fail_cancelled(task, run_id)
      when is_map(task) and is_binary(run_id) and run_id != "" do
    state = %{task: task, run_id: run_id}
    project_id = project_id(state)

    if provider_tracked?(state) and provider_enabled?(project_id) do
      issue_id = provider_task_id(state)

      case TaskProviderEffect.held?(run_id, issue_id) do
        {:ok, true} ->
          failure_reason = %{
            reason: "run cancelled",
            transition_comment: "foreman-run-cancelled:#{run_id}"
          }

          TaskProviderEffect.run(run_id, project_id, :fail, issue_id, fn ->
            fail(project_id, issue_id, run_id, failure_reason)
          end)

        {:ok, false} ->
          :not_held

        {:error, _reason} = error ->
          error
      end
    else
      :untracked
    end
  end

  # TRD-015: Retry helper for the task provider's `fail` on transient errors.
  #
  # Attempt 1 ran synchronously in `attempt_task_fail/4`, BEFORE `run.fail` (see
  # `emit_phase_failure/4`); this runs after `run.fail`, with that attempt's outcome.
  # The provider notification (e.g. Beads `--status blocked`) is best-effort relative
  # to run termination - its outcome never gates whether the run is terminal.
  #
  # This is called synchronously from this GenServer's
  # `handle_cast`/`handle_info` path, and `finalize_terminal_and_stop/2`
  # normally runs immediately after it returns. The full retry schedule
  # (1s, 5s, 15s-settle backoff — up to ~21s) previously ran inline via
  # `Process.sleep`, which blocked this run's entire mailbox (heartbeats,
  # cancellation, status queries) for that duration and risked tripping
  # stall/crash-loop detection for a process that was merely backing off.
  # A `Process.send_after/3`-based retry does not fix this: the process
  # frequently stops (`{:stop, :normal, ...}`) moments later, and the
  # scheduled message is silently dropped. So only the first, synchronous
  # attempt can influence the caller's return value; a transient failure on
  # that attempt hands off retries 2 and 3 to a detached `Task.start/1` —
  # the same off-process pattern `Overwatch.WorkerSupervisor.stop_worker/2`
  # uses above for the identical "must not block this callback, and does
  # not need to outlive as a live GenServer" reason — and returns `:ok`
  # immediately. The eventual outcome is reported via
  # `dispatch_task_execution_fail/2` (success) or `Logger.error/1`
  # (retries exhausted) from inside that task. Those retries start at least a
  # second after `run.fail`, so they never overlap the Dispatcher's lease release.
  defp finish_task_failure(state, reason, attempt) do
    case attempt do
      done when done in [:untracked, :provider_failed] ->
        dispatch_task_execution_fail(state, reason)

      {:permanent, error_reason} ->
        {:error, error_reason}

      {:retry, failure_reason} ->
        project_id = project_id(state)
        task_id = provider_task_id(state)
        run_id = state.run_id

        Task.start(fn ->
          case fail_retry_loop(project_id, task_id, run_id, failure_reason, 2) do
            {:ok, _issue} ->
              report_retry_dispatch_result(dispatch_task_execution_fail(state, reason), run_id)

            {:error, final_reason} ->
              Logger.error(
                "RunExecutor #{run_id} task-provider fail notification exhausted retries: " <>
                  inspect(final_reason)
              )
          end
        end)

        :ok
    end
  end

  # `fail/4`'s real implementation (`BeadsAdapter.fail/3`) returns
  # `{:error, %ProviderError{}}`, never a bare atom — `retryable?` on that
  # struct is Beads's own signal for whether the failure is worth retrying
  # (per-code mapping in `BeadsAdapterCodeMap`). `FailureClassifier.classify/1`
  # only recognizes specific atoms and defaults everything else, structs
  # included, to `:permanent`; called directly on a `%ProviderError{}` it
  # would silently make this retry mechanism dead code against the
  # production adapter. Normalize the struct's own signal first, and fall
  # back to `FailureClassifier` only for the bare-atom reasons this
  # module's own preflight/claim paths still produce.
  defp classify_fail_reason(%ProviderError{retryable?: true}), do: :transient
  defp classify_fail_reason(%ProviderError{retryable?: false}), do: :permanent
  defp classify_fail_reason(reason), do: FailureClassifier.classify(reason)

  # The detached retry task has no caller left to propagate a failed
  # dispatch to — log it instead of silently discarding, matching the
  # visibility the synchronous path already gets via `emit_phase_failure/4`'s
  # `with`/`else` logging for the same dispatch call.
  defp report_retry_dispatch_result(:ok, _run_id), do: :ok

  defp report_retry_dispatch_result({:error, reason}, run_id) do
    Logger.error(
      "RunExecutor #{run_id} task.execution_fail dispatch failed after successful retry: " <>
        inspect(reason)
    )
  end

  # Attempts 2 and 3 of the fail/4 retry schedule (attempt 1 already ran
  # synchronously in `fail_with_retry/6`). Runs only inside the detached
  # task started there, so `Process.sleep` here never touches the
  # RunExecutor GenServer's mailbox.
  defp fail_retry_loop(project_id, task_id, run_id, reason, attempt) do
    wait_time_ms =
      case attempt do
        2 -> 1_000
        3 -> 5_000
      end

    Process.sleep(wait_time_ms)

    case fail(project_id, task_id, run_id, reason) do
      {:ok, result} ->
        {:ok, result}

      {:error, error_reason} ->
        case classify_fail_reason(error_reason) do
          :permanent ->
            {:error, error_reason}

          :transient when attempt < 3 ->
            fail_retry_loop(project_id, task_id, run_id, reason, attempt + 1)

          :transient ->
            Process.sleep(15_000)
            {:error, {:transient_exhausted, error_reason}}
        end
    end
  end

  defp via_tuple(run_id) do
    {:via, Registry, {ForemanServer.RunExecutorRegistry, run_id}}
  end

  # The `task_projection` is the in-memory snapshot Foreman's
  # `ProjectionStore` builds after deserializing the `TaskApproved`
  # event payload. The outer map uses atom keys (`:workflow_snapshot`,
  # `:run_id`, …) but the inner `workflow_snapshot` value carries
  # JSON-decoded string keys only, because the resolved phase is frozen onto a
  # domain event and round-trips through JSON.
  #
  # Accept either convention here and normalize once, so every downstream read
  # is a plain atom lookup (AGENTS.md §5.4). Previously each consumer
  # compensated with `Map.get(spec, :k) || Map.get(spec, "k")`.
  defp extract_phase_specs(task) do
    snapshot =
      Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

    case Map.get(snapshot, :phases) || Map.get(snapshot, "phases") do
      phases when is_list(phases) -> PhaseSpec.normalize_all(phases)
      _ -> []
    end
  end

  # The workflow's `worktree:` block, read from the same frozen
  # `workflow_snapshot` the phases come from. It is a WORKFLOW-level key beside
  # `name:` and `phases:` — a run has one worktree, so there is nothing for a
  # phase to declare about it (see `WorktreeSpec`). `nil` means the workflow
  # declared no block and every default applies.
  defp extract_worktree_spec(task) do
    snapshot =
      Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

    WorktreeSpec.normalize(Map.get(snapshot, :worktree) || Map.get(snapshot, "worktree"))
  end

  # The workflow's `sandbox:` name ("docker"), read from the frozen snapshot beside
  # `worktree:`. `nil` (absent) runs on the host, as every run did before.
  defp extract_sandbox(task) do
    snapshot =
      Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

    case Map.get(snapshot, :sandbox) || Map.get(snapshot, "sandbox") do
      name when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  @impl true
  def init({run_id, task_projection, opts}) do
    phase_specs = extract_phase_specs(task_projection)

    plan_context =
      case plan_context_for(task_projection) do
        {:ok, ctx} -> ctx
        {:error, reason} -> %{__plan_context_error__: reason}
      end

    resume_from = Keyword.get(opts, :resume_from, 0)

    state = %{
      run_id: run_id,
      task: task_projection,
      phase_specs: phase_specs,
      worktree_spec: extract_worktree_spec(task_projection),
      sandbox: extract_sandbox(task_projection),
      resume_session: Keyword.get(opts, :resume_session),
      current_phase: nil,
      completed: if(resume_from > 0, do: Enum.to_list(0..(resume_from - 1)), else: []),
      phase_statuses: %{},
      status: :ready,
      artifact_base: default_artifact_base(),
      plan_context: plan_context,
      resume_from: resume_from,
      resuming?: Keyword.get(opts, :resume_from) != nil,
      project_settings: latch_project_settings(task_projection),
      skill_verdicts: %{}
    }

    Process.send_after(self(), :kickoff, 0)
    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    maybe_stop_shell_session(state)
    RunControl.clear(state.run_id)
    :ok
  end

  @impl true
  def handle_info(:kickoff, state) do
    case plan_context_error(state) do
      {:error, reason} ->
        Logger.warning(
          "RunExecutor plan context for #{state.run_id} rejected: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.plan_context",
          outcome: "error",
          reason: inspect(reason)
        )

        _ = dispatch_task_execution_fail(state, {:plan_context_error, reason})
        finalize_terminal_and_stop(state, {:plan_context_error, reason})

      :ok ->
        case resolve_run_repo_set(state) do
          {:ok, state} ->
            kickoff_preflight(state)

          {:error, reason} ->
            Logger.warning(
              "RunExecutor repository set for #{state.run_id} rejected: #{inspect(reason)}",
              run_id: state.run_id,
              task_id: task_id(state),
              operation: "run_executor.repo_set",
              outcome: "error",
              reason: inspect(reason)
            )

            _ = dispatch_task_execution_fail(state, {:run_repo_set_rejected, reason})
            finalize_terminal_and_stop(state, {:run_repo_set_rejected, reason})
        end
    end
  end

  @impl true
  def handle_info({:retry_terminal_dispatch, reason, attempt_kind, attempt}, state) do
    case finalize_terminal_dispatch(state, reason, attempt_kind, attempt) do
      :ok -> {:stop, :normal, %{state | status: :failed}}
      :retry -> {:noreply, %{state | status: :failed}}
    end
  end

  # `{:worker_result, _}` is normally consumed by the blocking receive inside
  # `wait_for_worker_result/4`, which every timeout path now drains. This clause
  # exists for the one window that receive cannot cover: the deadline fires, the
  # drain runs against an empty mailbox, and a late worker (or a duplicate
  # LaunchWorker re-launch, whose result has no left-over waiter by design — see
  # the comment in the worker test double in run_executor_test.exs) delivers its
  # result afterwards.
  #
  # Silently dropping it would let it sit in the mailbox until the NEXT phase's
  # `wait_for_worker_result/4` matched it immediately and committed the previous
  # phase's output as its own artifact. So the result is logged with run context
  # and discarded — an operator can still see that a result arrived late, which
  # is exactly the evidence a timeout-only view of the run is missing.
  #
  # This is a targeted clause on a specific message shape, not a permissive
  # catch-all: every other unexpected message still falls through to the default
  # `handle_info/2` behaviour (AGENTS.md §5.2).
  @impl true
  def handle_info({:worker_result, result}, state) do
    Logger.warning(
      "RunExecutor #{state.run_id} discarding stray worker_result with no waiter " <>
        "(#{inspect(result)}); a phase's wait had already ended",
      run_id: state.run_id,
      task_id: task_id(state),
      operation: "run_executor.stale_worker_result"
    )

    {:noreply, state}
  end

  defp kickoff_preflight(state) do
    case preflight_network_isolation(state) do
      {:error, reason} ->
        # The host workflow door cannot enforce `environment.network`. The
        # run ends here, before the task claim, the worktree and any phase.
        Logger.warning(
          "RunExecutor #{state.run_id} refused: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.network_isolation_preflight",
          outcome: "error",
          reason: inspect(reason)
        )

        _ = dispatch_task_execution_fail(state, reason)
        finalize_terminal_and_stop(state, reason)

      :ok ->
        kickoff_provider_preflight(state)
    end
  end

  # A RunExecutor launch is a host workflow launch (`ExecutionProfile.host_backend/0`) unless the workflow
  # declares `sandbox: docker` (`launch_backend/1`: the docker backend, whose launch applies the policy). A project with no `environment.network`
  # policy reads as the default policy and proceeds. Applies to a resumed run
  # too: a policy that cannot be honoured is refused whenever the run starts
  # executing, not only on its first start.
  defp preflight_network_isolation(state) do
    case project_id(state) do
      id when is_binary(id) and id != "" ->
        policy = id |> ProjectEnvironment.environment() |> Map.fetch!("network")
        NetworkPolicy.check_backend(policy, launch_backend(state))

      _no_project ->
        :ok
    end
  end

  defp kickoff_provider_preflight(state) do
    case preflight_providers_and_models(state) do
      {:error, failures} ->
        # `PreflightFailure.summarize/1` renders one clause per refusal as
        # the stable phrase an operator (or a log grep) keys on. The class
        # atoms the struct carries name the same four causes, so both
        # appear: the phrase is the human-facing contract, the struct is
        # what the run's terminal reason persists.
        summaries = Enum.map_join(failures, "; ", &PreflightFailure.summarize/1)

        Logger.warning(
          "RunExecutor provider/model preflight for #{state.run_id} rejected: #{summaries}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.provider_model_preflight",
          outcome: "error",
          reason: inspect(failures)
        )

        _ = dispatch_task_execution_fail(state, {:provider_model_preflight_failed, failures})
        finalize_terminal_and_stop(state, {:provider_model_preflight_failed, failures})

      :ok ->
        kickoff_skill_preflight(state)
    end
  end

  # TRD-022 / AC-007-2: every `command:` phase that names a skill is resolved
  # against the provider that will launch it, after the provider/model check and
  # before the claim, the worktree and the first phase. `:missing` refuses the
  # run; `:unverifiable` never blocks and rides on that phase's execution
  # profile. The terminal reason is its own tuple, never
  # `:provider_model_preflight_failed`, so neither names the other's contents.
  defp kickoff_skill_preflight(state) do
    case preflight_skills(state) do
      {:error, failures} ->
        summaries = Enum.map_join(failures, "; ", &PreflightFailure.summarize/1)

        Logger.warning(
          "RunExecutor skill preflight for #{state.run_id} rejected: #{summaries}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.skill_preflight",
          outcome: "error",
          reason: inspect(failures)
        )

        _ = dispatch_task_execution_fail(state, {:capability_preflight_failed, failures})
        finalize_terminal_and_stop(state, {:capability_preflight_failed, failures})

      {:ok, verdicts, unverifiable} ->
        # An unverifiable skill never blocks, but the run proceeds on a promise
        # nobody checked: say so, once per phase (AGENTS.md: warn where the
        # consequence is merely invisible).
        for %{phase: phase, skill: skill, provider: provider, reason: reason} <- unverifiable do
          why = if reason, do: " (project env unresolved: #{inspect(reason)})", else: ""

          Logger.warning(
            "RunExecutor skill preflight for #{state.run_id} could not verify skill " <>
              "#{inspect(skill)} of phase #{inspect(phase)} for provider #{inspect(provider)} " <>
              "on the #{inspect(ExecutionProfile.host_backend())} backend#{why}; the run proceeds",
            run_id: state.run_id,
            task_id: task_id(state),
            operation: "run_executor.skill_preflight",
            outcome: "unverifiable",
            phase: inspect(phase),
            skill: skill,
            provider: inspect(provider),
            backend: inspect(ExecutionProfile.host_backend()),
            reason: if(reason, do: "project_env_unresolved: #{inspect(reason)}")
          )
        end

        handle_kickoff_ready(Map.put(state, :skill_verdicts, verdicts))
    end
  end

  # TRD-016: Verify claim/3 fires before phase 1 dispatch
  # This function is the kickoff_ready handler that runs when all prerequisites pass.
  # `maybe_claim_task/1` (line 363) calls the TaskProvider.claim/3 before any phase work starts.
  defp handle_kickoff_ready(state) do
    case resume_prelude(state) do
      {:error, {:resume_context_unresolvable, reason}} ->
        Logger.error(
          "RunExecutor #{state.run_id} resume context unresolvable: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.resume",
          outcome: "error",
          reason: inspect(reason)
        )

        finalize_terminal_and_stop(state, {:resume_context_unresolvable, reason})

      {:error, {:resume_worktree_prune_failed, repo_path, code, output} = reason} ->
        Logger.error(
          "RunExecutor #{state.run_id} could not prune the worktree record in #{repo_path} " <>
            "(exit #{code}): #{output}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.resume",
          outcome: "error",
          reason: inspect(reason)
        )

        finalize_terminal_and_stop(state, reason)

      {:error, {:resume_attempt_not_recorded, reason}} ->
        Logger.error(
          "RunExecutor #{state.run_id} could not record the resumed attempt: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.resume",
          outcome: "error",
          reason: inspect(reason)
        )

        finalize_terminal_and_stop(state, {:resume_attempt_not_recorded, reason})

      {:ok, state} ->
        continue_kickoff(state)
    end
  end

  # Resume re-entry in order: rehydrate the worktree (which reaps orphaned
  # agents), record the run's recovery, then record the phase attempt, so
  # neither record precedes the reap. A no-op for a fresh run.
  defp resume_prelude(state) do
    with {:ok, state} <- tag_error(rehydrate_resume_context(state), :resume_context_unresolvable),
         :ok <- tag_error(record_run_recovery(state), :resume_attempt_not_recorded),
         {:ok, state} <- tag_error(record_resume_attempt(state), :resume_attempt_not_recorded) do
      {:ok, state}
    end
  end

  # A prune failure has its own tag: `:resume_context_unresolvable` means the
  # run's base could not be resolved (AC-002-3).
  defp tag_error({:error, {:resume_worktree_prune_failed, _, _, _}} = error, _tag), do: error
  defp tag_error({:error, reason}, tag), do: {:error, {tag, reason}}
  defp tag_error(other, _tag), do: other

  # A restart that finds the resume phase still `in_progress` is one more
  # attempt at it. The Phase aggregate stamps the attempt; the command id
  # carries the incarnation, so a repeat within one boot appends nothing while
  # every restart appends a new `PhaseRetried`. Runs after
  # `rehydrate_resume_context/1` so orphaned agents are already reaped.
  #
  # That `PhaseRetried` is the first phase event after the resume, so it
  # carries `prior_worktree_discarded` when the rehydrate found a worktree it
  # could not reuse, and the discard is then cleared from the state. When no
  # phase is in flight the discard stays for the next `PhaseStarted`
  # (`emit_phase_start/3`).
  defp record_resume_attempt(%{resuming?: false} = state), do: {:ok, state}

  defp record_resume_attempt(%{resuming?: true} = state) do
    case Enum.at(state.phase_specs, state.resume_from) do
      nil ->
        {:ok, state}

      phase_spec ->
        number = phase_number(phase_spec, state.resume_from)
        phase_id = Identity.phase_id(state.run_id, number)

        if phase_in_progress?(state.run_id, phase_id) do
          with :ok <- dispatch_resume_retry(state, phase_id, number) do
            {:ok, Map.delete(state, :prior_worktree_discarded)}
          end
        else
          {:ok, state}
        end
    end
  end

  defp phase_in_progress?(run_id, phase_id) do
    run_id
    |> ProjectionStore.phases_for_run()
    |> Enum.any?(&(&1.phase_id == phase_id and &1.status == "in_progress"))
  end

  defp dispatch_resume_retry(state, phase_id, number) do
    payload =
      maybe_put_discard(
        %{
          run_id: state.run_id,
          phase_id: phase_id,
          index: number,
          reason: "resumed",
          input_artifacts: phase_input_artifacts(state.run_id, number)
        },
        state
      )

    case dispatch_system(
           "phase.retry",
           payload,
           state.run_id,
           "#{ForemanServer.Incarnation.id()}:#{phase_id}:#{number}",
           "phase:#{state.run_id}:#{phase_id}"
         ) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp maybe_put_discard(payload, state) do
    case Map.get(state, :prior_worktree_discarded) do
      nil -> payload
      discard -> Map.put(payload, :prior_worktree_discarded, discard)
    end
  end

  # Every resume, a restart's or an operator's `run.resume` (`resuming?` cannot
  # tell them apart), records its own time since boot on the run. The command id
  # carries the incarnation, so a repeat within one boot appends nothing and a
  # new boot appends one more. The time is only measured and reported
  # (`run.recovery`, telemetry); nothing fails the run on it.
  defp record_run_recovery(%{resuming?: false}), do: :ok

  defp record_run_recovery(%{resuming?: true} = state) do
    elapsed_since_boot_ms = System.monotonic_time(:millisecond) - Incarnation.started_at_ms()

    case dispatch_system(
           "run.recovery_attempt",
           %{
             run_id: state.run_id,
             outcome: "resumed",
             elapsed_since_boot_ms: elapsed_since_boot_ms
           },
           state.run_id,
           Incarnation.id(),
           "run:#{state.run_id}"
         ) do
      {:ok, recorded} ->
        unless Actor.replayed?(recorded) do
          :telemetry.execute(@resumed_event, %{elapsed_since_boot_ms: elapsed_since_boot_ms}, %{
            run_id: state.run_id,
            outcome: "resumed"
          })
        end

        :ok

      {:error, _} = error ->
        error
    end
  end

  defp continue_kickoff(state) do
    claim_result = if state.resuming?, do: :ok, else: maybe_claim_task(state)

    case claim_result do
      :ok ->
        hand_back_if_cancelled_during_claim(state)
        run_phases(state)

      {:error, reason} ->
        Logger.warning("RunExecutor claim #{task_id(state)} failed: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.task_claim",
          outcome: "error",
          reason: inspect(reason)
        )

        _ = dispatch_task_execution_fail(state, {:claim_failure, reason})
        finalize_terminal_and_stop(state, {:claim_failure, reason})
    end
  end

  # A cancel that lands while the claim is in flight: `BootReconciliation`'s hand-back found the
  # claim unsettled (`:not_held`) and nothing else would return the bead once the run stops on its
  # cancel. So right after the claim succeeds the executor calls `fail_cancelled/2` itself, under
  # the same effect key (whichever of the two runs second dedupes; `held?/2` makes it a no-op for a
  # run that already completed or failed the issue).
  # A provider error or exit is logged and never changes the run's cancel flow.
  defp hand_back_if_cancelled_during_claim(state) do
    if run_cancelled?(state) do
      case fail_cancelled(state.task, state.run_id) do
        {:error, reason} -> log_hand_back_failure(state, reason)
        _ -> :ok
      end
    end

    :ok
  catch
    # The realistic failure is the Beads lease timing out: the provider call exits the GenServer
    # call. A genuine raise propagates (a crash beats a lie).
    :exit, reason ->
      log_hand_back_failure(state, {:exit, reason})
      :ok
  end

  defp log_hand_back_failure(state, reason) do
    Logger.error(
      "RunExecutor hand-back of #{task_id(state)} after a cancel during its claim failed: #{inspect(reason)}",
      run_id: state.run_id,
      task_id: task_id(state),
      operation: "run_executor.cancel_hand_back",
      outcome: "error",
      reason: inspect(reason)
    )
  end

  # Was this run already cancelled? The durable answer is the task projection: the cancel's
  # acknowledgement (`task.run_terminated`, outcome `cancelled`) bound this run id to the task and
  # failed it as `run_cancelled`. It survives an executor restart and `RunControl`'s cache (an ETS
  # mailbox wiped on terminate/resume), but the projection is eventually consistent, so the
  # Dispatcher's synchronous cancel intent is read too: either one is enough.
  defp run_cancelled?(state) do
    RunControl.intent(state.run_id) == :cancel or
      case ProjectionStore.task_projection(task_id(state)) do
        %{acknowledged_run_id: run_id, failure_reason: "run_cancelled"} -> run_id == state.run_id
        _ -> false
      end
  end

  # Runs every phase from `state.resume_from` to the end as ONE engine
  # program: `Workflow.Lowering` compiles the manifest, `Exec.Engine`
  # executes it, and `Workflow.JobsiteObserver` carries this executor's run
  # state through it and performs every Foreman-specific step.
  #
  # Replies at the same three exits the per-phase loop this replaced had: the
  # run reached its end (finalize), an operator's pause/cancel stopped it
  # (`{:stop, :normal, _}` with that status, never finalized), or a phase
  # failed (the bounded-retry terminal helper).
  defp run_phases(state) do
    case Enum.at(state.phase_specs, state.resume_from) do
      nil ->
        # Resuming a run whose every phase already completed. This executor started
        # from a fresh state, so the two values AutoPR derives its PR from (the base
        # branch and the run's head branch) were never loaded; without them
        # `finalize_run/1` fails `:auto_pr_base_branch_unresolved`.
        state =
          state
          |> remember_run_base_branch()
          |> remember_worktree(Map.get(state, :run_worktree))

        case finalize_run(state) do
          {:ok, finalized_state} -> {:noreply, finalized_state}
          {:error, reason} -> initialization_failed(state, reason)
        end

      _first_phase ->
        # Read the checkout's branch before the first phase can move anything,
        # so `finalize_run/1` knows which branch the run's work was cut from.
        state = remember_run_base_branch(state)

        case run_sandbox(state) do
          {:ok, sandbox, network_cleanup} ->
            lowering_ctx = %{
              run_id: state.run_id,
              worktree_spec: state.worktree_spec,
              start_index: state.resume_from,
              sandbox: sandbox
            }

            case Lowering.lower(state.phase_specs, lowering_ctx) do
              {:ok, program} ->
                run_program(state, program, network_cleanup)

              {:error, %JobsiteError{details: %{index: index, reason: reason}}} ->
                network_cleanup.()
                refuse_phase(state, index, reason)
            end

          {:error, reason} ->
            initialization_failed(state, reason)
        end
    end
  end

  # A phase `Lowering` refuses is failed the way phase validation always
  # failed it — `phase.fail` for that phase, which also fails the run — but
  # before any phase runs, so nothing is provisioned for a manifest that could
  # never complete.
  defp refuse_phase(state, index, reason) do
    phase_spec = Enum.at(state.phase_specs, index)

    reported =
      case emit_phase_failure(state, phase_spec, phase_number(phase_spec, index), reason) do
        :ok -> reason
        {:error, lifecycle_reason} -> lifecycle_reason
      end

    initialization_failed(state, reported)
  end

  # The run's sandbox, or `nil` for a host run. Docker only (the manifest validator
  # refuses any other name). The project's `environment.network` policy is enforced
  # here and ONLY here: a host run cannot enforce it, which is the documented
  # limitation of the workflow door, so the policy is a ceiling exactly when the
  # manifest asked for isolation. `network_cleanup` removes the policy's network and
  # sidecar and must run however the program ends.
  #
  # Refused: more than one repository (the extra worktrees are not mounted into the
  # container, so the agent could not reach them).
  defp run_sandbox(%{sandbox: "docker", run_repos: %{}}),
    do: {:error, {:sandbox_unsupported, :multi_repo}}

  defp run_sandbox(%{sandbox: "docker"} = state) do
    {provider, config} = ForemanServer.Exec.Sandboxes.docker()

    with {:ok, config, network_cleanup} <- apply_run_network_policy(state, provider, config) do
      {:ok, %{provider: provider, config: config}, network_cleanup}
    end
  end

  defp run_sandbox(_state), do: {:ok, nil, fn -> :ok end}

  defp apply_run_network_policy(state, provider, config) do
    with id when is_binary(id) and id != "" <- project_id(state),
         %{"network" => policy} <- ForemanServer.ProjectEnvironment.environment(id) do
      case ForemanServer.Exec.NetworkPolicy.apply(policy, provider, config, state.run_id) do
        {:ok, config, cleanup} -> {:ok, config, cleanup}
        {:error, %JobsiteError{code: code}} -> {:error, {:network_policy, code}}
      end
    else
      _no_project_policy -> {:ok, config, fn -> :ok end}
    end
  end

  defp run_program(state, program, network_cleanup) do
    ctx = %JobsiteContext{jobsite_id: state.run_id, repo_path: vcs_working_directory(state)}

    result =
      JobsiteEngine.run_program(program, ctx,
        observer: JobsiteObserver,
        observer_state: JobsiteObserver.new(state),
        intent: fn -> engine_intent(state.run_id) end
      )

    # The program's `:release` step closes the sandbox only when it is reached; a pause,
    # cancel or failure ends the program earlier. Closing again after `:release` is a
    # harmless no-op on the provider, and the network policy is removed on every exit.
    release_sandbox(result)
    network_cleanup.()

    case result do
      {:ok, _ctx, %{executor: executor}} ->
        finish_phases(executor)

      {:interrupted, kind, _reason, _ctx, observer_state} ->
        stop_interrupted(kind, observer_state)

      {:error, %JobsiteError{} = error, _ctx, observer_state} ->
        fail_phases(state, error, observer_state)
    end
  end

  defp release_sandbox({:ok, ctx, _observer_state}), do: close_ctx_sandbox(ctx)

  defp release_sandbox({:interrupted, _kind, _reason, ctx, _observer_state}),
    do: close_ctx_sandbox(ctx)

  defp release_sandbox({:error, _error, ctx, _observer_state}), do: close_ctx_sandbox(ctx)

  defp close_ctx_sandbox(%JobsiteContext{sandbox: nil}), do: :ok

  defp close_ctx_sandbox(%JobsiteContext{sandbox: sandbox}) do
    _ = sandbox.provider.close(sandbox.state)
    :ok
  end

  # How an operator's `run.pause`/`run.cancel` reaches the engine between
  # phases. Total over the three shapes `RunControl.intent/1` can return.
  defp engine_intent(run_id) do
    case RunControl.intent(run_id) do
      :pause -> {:pause, "paused"}
      :cancel -> {:cancel, "cancelled"}
      nil -> :none
    end
  end

  # An interruption reports as a stop with that status and never finalizes. One
  # that arrives with no phase in flight was the engine's own between-phases
  # check; one that arrives mid-phase was already logged (and, for a pause,
  # committed) by `handle_phase_body_error/6`. A cancel also sweeps the run's worktrees for the
  # tool processes the cancelled agent left behind (`reap_cancelled_run_agents/1`).
  defp stop_interrupted(kind, %{executor: executor, phase: phase}) do
    {status, verb} =
      case kind do
        :pause -> {:paused, "paused"}
        :cancel -> {:cancelled, "cancelled"}
      end

    if phase == nil do
      next_index = executor.completed |> Enum.max(fn -> -1 end) |> Kernel.+(1)
      next_spec = Enum.at(executor.phase_specs, next_index)
      phase_index = if next_spec, do: phase_number(next_spec, next_index), else: next_index + 1

      Logger.info(
        "RunExecutor #{executor.run_id} #{verb} before phase #{phase_index} started",
        run_id: executor.run_id,
        task_id: task_id(executor),
        phase_index: phase_index,
        operation: "run_executor.#{if kind == :pause, do: "pause", else: "cancel"}"
      )
    end

    if kind == :cancel, do: reap_cancelled_run_agents(executor)

    {:stop, :normal, %{executor | status: status}}
  end

  # The run's phases all completed. `Workflow.JobsiteObserver` cannot guard
  # this edge — nothing is left for the engine to start — so the pause/cancel
  # check happens here: without it a `run.pause`/`run.cancel` racing the last
  # phase's completion would still let `maybe_complete_task`, AutoPR and
  # `RunCompleted` all fire. The last phase already committed its own work, so
  # there is nothing to commit either way: `:pause` leaves the run resumable
  # (resuming with every phase complete re-enters `run_phases/1` at an
  # out-of-range index and finalizes normally), `:cancel` stops without
  # finalizing.
  defp finish_phases(state) do
    last_index = state.completed |> Enum.max(fn -> nil end)

    case RunControl.intent(state.run_id) do
      :pause ->
        Logger.info(
          "RunExecutor #{state.run_id} paused after phase #{last_index} completed, before finalize",
          run_id: state.run_id,
          task_id: task_id(state),
          phase_index: last_index,
          operation: "run_executor.pause"
        )

        {:stop, :normal, %{state | status: :paused}}

      :cancel ->
        Logger.info(
          "RunExecutor #{state.run_id} cancelled after phase #{last_index} completed, before finalize",
          run_id: state.run_id,
          task_id: task_id(state),
          phase_index: last_index,
          operation: "run_executor.cancel"
        )

        reap_cancelled_run_agents(state)

        {:stop, :normal, %{state | status: :cancelled}}

      nil ->
        Logger.info(
          "RunExecutor #{state.run_id} all #{length(state.phase_specs)} phases complete; finalizing",
          run_id: state.run_id,
          task_id: task_id(state),
          operation: "run_executor.finalize",
          outcome: "start"
        )

        case finalize_run(state) do
          {:ok, finalized_state} ->
            {:noreply, finalized_state}

          {:error, reason} ->
            Logger.error("RunExecutor #{state.run_id} finalize_run failed: #{inspect(reason)}",
              run_id: state.run_id,
              task_id: task_id(state),
              operation: "run_executor.finalize",
              outcome: "error",
              reason: inspect(reason)
            )

            finalize_terminal_and_stop(state, {:finalize_run_failed, reason})
        end
    end
  end

  # A failure out of the program. `Workflow.JobsiteObserver` already emitted
  # `phase.fail` (and so `run.fail`) for it; if the run is still non-terminal
  # here the very first terminal dispatch was rejected (transport, aggregate
  # reject, ...), so the reason is re-routed through the bounded retry helper
  # rather than dropped on the floor. The first phase to run reports as an
  # initialization failure and later ones as that phase's start failure — the
  # tags the per-phase loop always used. The state finalized is the observer's,
  # not the pre-run one: a phase that provisioned the worktree and then failed
  # must finalize with it, or `cleanup_run_worktree/2` cannot see the checkout
  # it is supposed to reclaim.
  defp fail_phases(state, %JobsiteError{details: details} = error, %{executor: executor}) do
    reason = Map.get(details, :reason, error)
    index = Map.get(details, :phase_idx, state.resume_from)

    if index == state.resume_from do
      initialization_failed(executor, reason)
    else
      finalize_terminal_and_stop(executor, {:phase_start_failed, index, reason})
    end
  end

  defp initialization_failed(state, reason) do
    Logger.error(
      "RunExecutor #{state.run_id} run_phases(#{state.resume_from}) failed: #{inspect(reason)}",
      run_id: state.run_id,
      task_id: task_id(state),
      phase_index: state.resume_from,
      operation: "run_executor.phase_start",
      outcome: "error",
      reason: inspect(reason)
    )

    finalize_terminal_and_stop(state, {:initialization_failed, reason})
  end

  # Resume re-entry: rehydrates `state.run_worktree` from the run's
  # persisted worktree projection so `ensure_run_worktree/2` reuses the
  # existing checkout (refreshing `base_ref` from HEAD) instead of trying
  # to `git worktree add` a path that already exists. A no-op for a
  # fresh (non-resuming) run.
  #
  # A worktree that cannot be reused (no entry, or an entry whose directory is
  # gone) is recorded in `state.prior_worktree_discarded`, to travel on the first
  # phase event after the resume. Only uncommitted changes are lost: committed
  # work lives on the run's branch, which provisioning re-attaches.
  defp rehydrate_resume_context(%{resuming?: false} = state), do: {:ok, state}

  defp rehydrate_resume_context(%{resuming?: true} = state) do
    name = Worktree.operation_id(state.run_id, nil)

    case find_resumable_worktree(state.run_id) do
      nil ->
        if worktree_expected?(state) do
          with :ok <- assert_resume_base_resolvable(state) do
            Logger.warning(
              "RunExecutor #{state.run_id} resume found no worktree entry for #{name}; provisioning a fresh worktree",
              run_id: state.run_id,
              task_id: task_id(state),
              operation: "run_executor.resume"
            )

            {:ok, Map.put(state, :prior_worktree_discarded, %{name: name, path: nil})}
          end
        else
          {:ok, state}
        end

      %{worktree_path: path} = entry when is_binary(path) and path != "" ->
        if File.dir?(path) do
          rehydrate_worktree_entry(state, entry)
        else
          discard_missing_worktree(state, entry, name)
        end

      entry ->
        rehydrate_worktree_entry(state, entry)
    end
  end

  # A missing entry only means lost work when a worktree was ever provisioned: a
  # run whose workflow disables worktrees has none, and a run resumed before its
  # first phase began never reached provisioning.
  defp worktree_expected?(state) do
    match?(%{enabled: false}, state.worktree_spec) == false and
      ProjectionStore.phases_for_run(state.run_id) != []
  end

  defp rehydrate_worktree_entry(state, entry) do
    with :ok <- reap_orphaned_agents(state, entry.worktree_path),
         {:ok, _project_root, _base_ref, implementation_key, trd_scope} <-
           resolve_run_base(state, state.worktree_spec || %{}, :local_only) do
      run_worktree = %{
        operation_id: entry.operation_id,
        worktree_path: entry.worktree_path,
        branch: entry.branch,
        base_ref: entry.base_ref,
        project_root: entry.repo_path,
        project_id: entry.project_id,
        cleanup: entry.cleanup,
        implementation_key: implementation_key,
        trd_scope: trd_scope
      }

      {:ok, state |> Map.put(:run_worktree, run_worktree) |> load_run_worktrees()}
    end
  end

  # The entry's directory is gone, so nothing in it can be running and there is
  # nothing to reuse. Git still lists the worktree and would refuse to add the
  # same path ("is a missing but already registered worktree"), so its record is
  # pruned before provisioning creates a fresh one.
  defp discard_missing_worktree(state, entry, name) do
    Logger.warning(
      "RunExecutor #{state.run_id} resume found worktree entry #{name} whose directory #{entry.worktree_path} is gone; its uncommitted changes are lost and a fresh worktree is provisioned",
      run_id: state.run_id,
      task_id: task_id(state),
      operation: "run_executor.resume"
    )

    with {_output, 0} <-
           System.cmd("git", ["-C", entry.repo_path, "worktree", "prune"], stderr_to_stdout: true),
         :ok <- assert_resume_base_resolvable(state) do
      {:ok, Map.put(state, :prior_worktree_discarded, %{name: name, path: entry.worktree_path})}
    else
      {output, code} when is_integer(code) ->
        {:error, {:resume_worktree_prune_failed, entry.repo_path, code, output}}

      {:error, _} = error ->
        error
    end
  end

  # A worktree that is re-provisioned on resume is cut from the run's base. When
  # that base cannot be resolved the run ends (`:resume_context_unresolvable`)
  # before any phase starts: the run is never cut from a guessed base.
  defp assert_resume_base_resolvable(state) do
    case resolve_provisioned_base(state, state.worktree_spec || %{}) do
      {:ok, _project_root, _base_ref, _implementation_key, _trd_scope} -> :ok
      {:error, _} = error -> error
    end
  end

  # A resumed run reuses its worktree, so an agent the dead server left running
  # in it would race the new one. `:lsof_*` failures only mean the scan could
  # not run; they are logged and the run continues. An orphan that survives
  # SIGKILL is a hard failure: reusing the worktree would be unsafe.
  defp reap_orphaned_agents(state, worktree_path) do
    case OrphanReaper.reap(worktree_path) do
      {:ok, _reaped} ->
        :ok

      {:error, {:orphan_survived, _} = reason} ->
        {:error, reason}

      {:error, reason} ->
        Logger.warning(
          "RunExecutor #{state.run_id} could not scan for orphaned agents in #{worktree_path}: #{inspect(reason)}",
          run_id: state.run_id,
          operation: "run_executor.resume"
        )

        :ok
    end
  end

  defp find_resumable_worktree(run_id) do
    operation_id = Worktree.operation_id(run_id, nil)
    Enum.find(ProjectionStore.worktrees_for_run(run_id), &(&1.operation_id == operation_id))
  end

  # Skips entirely when a phase declares neither `provider:` nor `models:` and
  # has no `command:` — a phase the harness launches by command needs its harness
  # installed even on the default provider (TRD-022), so it is checked too.
  # Unmodified non-command phases keep today's behavior exactly (readiness is
  # still checked later, per-phase, by JidoHarnessAdapter.execute/2). A run with
  # ANY invalid phase fails once, before phase 1, naming every bad phase — not
  # one at a time, deep into the run.
  #
  # This runs before `handle_kickoff_ready/1`, so before any worktree, branch,
  # or phase exists: a refused run executes zero phases by construction (see
  # `PreflightFailure` for why each refusal is its own class).
  defp preflight_providers_and_models(state) do
    {reversed_failures, _cache} =
      Enum.reduce(state.phase_specs, {[], %{}}, fn phase_spec, {failures, cache} ->
        case phase_provider_and_model_check(phase_spec, state, cache) do
          {:ok, cache} -> {failures, cache}
          {{:error, %PreflightFailure{} = failure}, cache} -> {[failure | failures], cache}
        end
      end)

    failures = Enum.reverse(reversed_failures)
    if failures == [], do: :ok, else: {:error, failures}
  end

  # A phase launched by a `command:` needs its harness whether or not the phase
  # declares a provider: the default provider (`request_provider/1`) is a
  # harness too.
  defp command_phase?(phase_spec), do: is_binary(Map.get(phase_spec, :command))

  # The provider that launches `phase_spec`: its declared one, else the default.
  defp phase_launch_provider(phase_spec) do
    JidoHarness.request_provider(%{context: %{"provider" => Map.get(phase_spec, :provider)}})
  end

  # Foreman owns the model of each phase (`ModelResolution`), so every pi phase
  # worker it launches is marked as a child session. Machine-wide pi extensions
  # honour `PI_SUBAGENT_CHILD=1` by standing down: `pi-advisor-flow` skips its
  # `setExecutorModel`/`setThinkingLevel` override and model-select sync, and
  # `pi-subagents` registers nothing at all. Deliberate trade-off: the marker
  # suppresses only that extension's model/effort override — its advisor gates
  # (`advisorPlanGate`, `advisorCompletionGate`, `advisorBlockOnBlocked`) are not
  # keyed on it, so a machine-wide advisor still supervises Foreman phases per its
  # own config. In exchange every phase runs on the model Foreman resolved.
  # Documented in `docs/user-guide.md` §7.3.
  defp maybe_put_pi_child_marker(env, :pi), do: Map.put(env, "PI_SUBAGENT_CHILD", "1")
  defp maybe_put_pi_child_marker(env, _provider), do: env

  # What pi will read at launch. The harness inherits the server's environment
  # overlaid with the project's environment record and secrets
  # (`jido_harness_worker.ex` `put_env/2`, `env_mode: :overlay`); Foreman sets no
  # `HOME` or `PI_CODING_AGENT_DIR` of its own. So the resolver's defaults (the
  # server's `PI_CODING_AGENT_DIR`, else `~/.pi/agent`) are right unless the
  # project's environment sets either one, and then the project's RAW value is
  # what the launch sees: it is passed through as `agent_dir:`/`home:` and
  # `SkillResolver` decides what it means (a relative agent dir is resolved by pi
  # against a launch cwd that does not exist yet, so it is unverifiable there).
  # `config :foreman_server, :skill_home` names a home to read instead of the
  # server user's: `home` is that directory and the agent directory is
  # `<home>/.pi/agent`, whatever the ambient environment says. The project root
  # is the registered checkout: no worktree exists at admission.
  #
  # A project environment that cannot be resolved is what the launch fails on
  # (`prepare_agent_launch/5` needs it too); the environment the launch would
  # have had is unknown, so no home is guessed: `{:unverifiable, error_class}`.
  # Only the error's class is kept, never its content (a value may be a secret).
  defp skill_resolve_opts(state) do
    case project_launch_env(state) do
      {:ok, launch_env} ->
        configured_home =
          case Application.get_env(:foreman_server, :skill_home) do
            home when is_binary(home) and home != "" -> home
            _unset -> nil
          end

        home = env_string(launch_env, "HOME") || configured_home

        agent_dir =
          case env_string(launch_env, "PI_CODING_AGENT_DIR") do
            nil when not is_nil(configured_home) -> Path.join(home, ".pi/agent")
            dir -> dir
          end

        {:ok,
         [home: home, agent_dir: agent_dir, project_root: project_path(state)]
         |> Enum.reject(fn {_key, value} -> is_nil(value) end)}

      {:error, class} ->
        {:unverifiable, class}
    end
  end

  defp env_string(env, name) do
    case Map.get(env, name) do
      value when is_binary(value) and value != "" -> value
      _unset -> nil
    end
  end

  # The project's environment as the launch will build it, or the CLASS of the
  # tagged error `project_env/1` returned (never the error's content). An
  # exception is not handled here: it propagates, as it would in the launch.
  defp project_launch_env(state) do
    case project_env(state) do
      {:ok, %{env: env}} -> {:ok, env}
      {:error, error} when is_tuple(error) and tuple_size(error) > 0 -> {:error, elem(error, 0)}
      {:error, _other} -> {:error, :unknown}
    end
  end

  defp unresolved_reason({:unverifiable, class}), do: class
  defp unresolved_reason({:ok, _opts}), do: nil

  # Resolves the skill each still-to-run `command:` phase names, against that
  # phase's launching provider and the project's checkout (no worktree exists at
  # admission). `{:ok, verdicts, unverifiable}` (`verdicts` is `%{phase_number =>
  # :available | :unverifiable}`, `unverifiable` the phases whose skill could not
  # be checked, for the log, each with the `reason` the environment was
  # unresolved or `nil`) or the `:skill_not_found` failures of every phase whose
  # skill is missing. A resumed run skips the phases it already completed: they
  # never launch again.
  defp preflight_skills(state) do
    backend = ExecutionProfile.host_backend()
    resolution = skill_resolve_opts(state)

    {failures, verdicts, unverifiable} =
      state.phase_specs
      |> Enum.with_index()
      |> Enum.drop(state.resume_from)
      |> Enum.reduce({[], %{}, []}, fn {phase_spec, index}, {failures, verdicts, unverifiable} ->
        with skill when is_binary(skill) <-
               Validator.skill_from_command(Map.get(phase_spec, :command)),
             provider = phase_launch_provider(phase_spec),
             verdict = skill_verdict(resolution, provider, skill, backend) do
          name = phase_spec_name(phase_spec)
          verdicts = Map.put(verdicts, phase_number(phase_spec, index), verdict)

          case verdict do
            :missing ->
              failure = %PreflightFailure{
                phase: name,
                provider: provider,
                class: :skill_not_found,
                backend: backend,
                skill: skill
              }

              {[failure | failures], verdicts, unverifiable}

            :unverifiable ->
              note = %{
                phase: name,
                skill: skill,
                provider: provider,
                reason: unresolved_reason(resolution)
              }

              {failures, verdicts, [note | unverifiable]}

            :available ->
              {failures, verdicts, unverifiable}
          end
        else
          _no_skill -> {failures, verdicts, unverifiable}
        end
      end)

    if failures == [],
      do: {:ok, verdicts, Enum.reverse(unverifiable)},
      else: {:error, Enum.reverse(failures)}
  end

  # An unresolved launch environment is never guessed at: the resolver is not
  # asked, whatever it would have said for the server's own home.
  defp skill_verdict({:ok, opts}, provider, skill, backend),
    do: SkillResolver.resolve(provider, skill, backend, opts)

  defp skill_verdict({:unverifiable, _class}, _provider, _skill, _backend), do: :unverifiable

  defp phase_provider_and_model_check(phase_spec, state, cache) do
    declared_provider = Map.get(phase_spec, :provider)
    %ModelResolution{model: model, source: model_source} = resolve_phase_model(phase_spec, state)

    if is_nil(declared_provider) and is_nil(model) and not command_phase?(phase_spec) do
      {:ok, cache}
    else
      name = phase_spec_name(phase_spec)
      provider = JidoHarness.request_provider(%{context: %{"provider" => declared_provider}})

      cond do
        provider not in JidoHarness.providers() ->
          {{:error,
            %PreflightFailure{
              phase: name,
              provider: provider,
              model: model,
              model_source: model_source,
              class: :provider_unsupported
            }}, cache}

        not ReadinessCheck.installed?(provider) ->
          {{:error,
            %PreflightFailure{
              phase: name,
              provider: provider,
              model: model,
              model_source: model_source,
              class: :provider_not_installed,
              detail: ReadinessCheck.install_hint(provider),
              backend: ExecutionProfile.host_backend(),
              skill: Validator.skill_from_command(Map.get(phase_spec, :command))
            }}, cache}

        true ->
          {result, cache} = cached_model_check(cache, provider, model)

          case result do
            :ok ->
              {:ok, cache}

            :unchecked ->
              {:ok, cache}

            {:error, {:model_not_found, _}} ->
              {{:error,
                %PreflightFailure{
                  phase: name,
                  provider: provider,
                  model: model,
                  model_source: model_source,
                  class: :model_not_found
                }}, cache}

            # The catalog could not be asked. Reported as its own class, never
            # folded into `:model_not_found`: an unanswered query is not
            # evidence of absence (§5.3).
            {:error, {:catalog_query_failed, detail}} ->
              {{:error,
                %PreflightFailure{
                  phase: name,
                  provider: provider,
                  model: model,
                  model_source: model_source,
                  class: :catalog_unavailable,
                  detail: detail
                }}, cache}

            {:error, other} ->
              {{:error,
                %PreflightFailure{
                  phase: name,
                  provider: provider,
                  model: model,
                  model_source: model_source,
                  class: :catalog_unavailable,
                  detail: {:unrecognized_catalog_result, other}
                }}, cache}
          end
      end
    end
  end

  # Model catalog checks are real I/O — `ModelCatalog.check/2` shells to `pi`
  # and is bounded at up to 5s. Two phases declaring the same {provider,
  # model} pair (e.g. review.yaml's two review phases) must not pay for that
  # subprocess twice on the run's kickoff path.
  defp cached_model_check(cache, provider, model) do
    case Map.fetch(cache, {provider, model}) do
      {:ok, result} ->
        {result, cache}

      :error ->
        result = ModelCatalog.check(provider, model)
        {result, Map.put(cache, {provider, model}, result)}
    end
  end

  # Records the most recent worktree so finalize_run/1 can derive the PR head
  # branch from Foreman's own state rather than depending on the agent printing
  # a FOREMAN_BRANCH marker into its artifact.
  defp remember_worktree(state, %{branch: branch} = record) when is_binary(branch) do
    Map.put(state, :last_worktree, %{
      branch: branch,
      base_ref: Map.get(record, :base_ref),
      worktree_path: Map.get(record, :worktree_path)
    })
  end

  defp remember_worktree(state, _record), do: state

  # Retains the run's worktree record so every later phase reuses the same
  # checkout instead of provisioning its own. Latched on key presence: the
  # first worktree-enabled phase provisions, the rest reuse. A phase that opted
  # out (`enabled: false`, record `nil`) must not clear a worktree an earlier
  # phase established, so only a real record is stored.
  defp remember_run_worktree(state, %{worktree_path: path} = record)
       when is_binary(path) and path != "" do
    Map.put_new(state, :run_worktree, record)
  end

  defp remember_run_worktree(state, _record), do: state

  # The PR base branch is the branch the run's work was cut from, recorded once
  # when the FIRST phase starts and never re-read.
  #
  # It is read from `vcs_working_directory/1` — the checkout AutoPR later runs
  # `git rev-list`, `git push`, and `gh pr create` in, so `--base` is
  # interpreted against the same repository the name came from — at the same
  # moment `phase_lineage_base_ref/2` resolves phase 1's `base_ref` from `HEAD`
  # of that checkout. Branch name and base commit therefore describe one state
  # of the repository.
  #
  # Resolving it at finalize time instead would answer "whichever branch the
  # operator has checked out now", which is not what the run was cut from. And
  # phase 1's `base_ref` cannot answer it alone: it is a commit SHA, while
  # `gh pr create --base` takes a branch name.
  #
  # Latched on key presence rather than phase index, because the value is a
  # run-level fact and later phases must not re-read a checkout the operator
  # may have switched. It deliberately does not hang off `remember_worktree/2`:
  # a phase declaring `worktree: enabled: false` provisions no worktree, yet
  # such a run can still land a PR through the `FOREMAN_BRANCH` override.
  #
  # A task continued from its source session's branch (`adopt --continue
  # --from-source-branch`, `TaskCreated.source_branch`) is cut from THAT branch
  # (`apply_source_branch/4`), so that branch is its base: the name comes from the
  # task, not from whichever branch the checkout is on.
  defp remember_run_base_branch(state) do
    if Map.has_key?(state, :run_base_branch) do
      state
    else
      case persisted_run_base_branch(state.run_id) do
        {:ok, branch} ->
          Map.put(state, :run_base_branch, {:ok, branch})

        :error ->
          resolved = resolve_run_base_branch(state)
          dispatch_run_base_branch(state.run_id, resolved)
          Map.put(state, :run_base_branch, resolved)
      end
    end
  end

  defp resolve_run_base_branch(state) do
    case source_branch(state) do
      nil -> checkout_branch(vcs_working_directory(state))
      branch -> {:ok, branch}
    end
  end

  # The branch the run is to be cut from, when its task names one. `state` may carry no task (the
  # base-branch tests build a bare state), which is the same as a task that names none.
  defp source_branch(state) do
    case Map.get(state, :task) do
      %{source_branch: branch} when is_binary(branch) -> branch
      _no_source_branch -> nil
    end
  end

  # Read-through cache: a resumed executor must see the SAME base branch a
  # prior attempt resolved, not whatever branch the registered checkout
  # happens to be on now (`checkout_branch/1` answers "what branch is HEAD
  # on right now", which is wrong once an operator has switched branches
  # between the pause and the resume). `CommandRouter.dispatch/2` applies
  # committed events to `ProjectionStore` synchronously as part of the same
  # call (`apply_projection_events/2`), so there is no async catch-up gap
  # here to account for: by the time `dispatch_run_base_branch/2` returns,
  # this read already sees the value it just wrote.
  defp persisted_run_base_branch(run_id) do
    case ProjectionStore.run(run_id) do
      %{base_branch: branch} when is_binary(branch) and branch != "" -> {:ok, branch}
      _ -> :error
    end
  end

  # Best-effort: persisting the base branch is what makes it resume-safe,
  # but a dispatch failure here must not fail the run — the caller already
  # stores the resolved value for THIS attempt regardless of whether the
  # dispatch below lands.
  defp dispatch_run_base_branch(run_id, {:ok, branch}) do
    CommandGateway.dispatch_system(%{
      type: "run.record_base_branch",
      command_id: "run_executor:base-branch:" <> run_id,
      aggregate_id: "run:#{run_id}",
      payload: %{run_id: run_id, base_branch: branch}
    })
  end

  defp dispatch_run_base_branch(_run_id, {:error, _reason}), do: :ok

  # `Exec.Git.current_branch/1` is `git symbolic-ref --quiet --short HEAD`,
  # which names the checked-out branch and exits non-zero on a detached HEAD.
  # `rev-parse --abbrev-ref HEAD` would instead print the literal `HEAD`
  # there, which `gh pr create --base` accepts as a ref name — a wrong PR
  # target that reads as a resolved answer.
  defp checkout_branch(repo_path) do
    case JobsiteGit.current_branch(repo_path) do
      {:ok, branch} ->
        {:ok, branch}

      # `--quiet` prints nothing when HEAD is simply not a symbolic ref, so
      # empty output is a detached checkout and anything else is git's own
      # complaint (directory missing, not a repository).
      {:error, %JobsiteError{details: %{reason: ""}}} ->
        {:error, {:checkout_branch_unresolvable, repo_path, :detached_head}}

      {:error, %JobsiteError{details: %{reason: detail}}} ->
        {:error, {:checkout_branch_unresolvable, repo_path, detail}}
    end
  end

  # `RunControl.intent/1` is how an operator's run.pause/run.cancel reaches
  # this synchronous phase loop: the dispatcher cancels the in-flight
  # harness run (unblocking `execute_agent/4` with an error), and this is
  # where that error is folded — as a pause (commit partial work, stop
  # clean), a cancel (stop clean, no commit), or — when no intent is
  # recorded — the existing PhaseFailed/TaskExecutionFailed path. Total
  # match over the three shapes `RunControl.intent/1` can return; no
  # catch-all.
  @doc false
  def handle_phase_body_error(state, phase_spec, phase_index, worktree_record, reason, err) do
    case RunControl.intent(state.run_id) do
      :pause ->
        pause_mid_phase(state, phase_spec, phase_index, worktree_record, reason)

      :cancel ->
        Logger.info(
          "RunExecutor #{state.run_id} phase #{phase_index} cancelled mid-execution: #{inspect(reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          phase_index: phase_index,
          operation: "run_executor.cancel"
        )

        {:stopped, %{state | status: :cancelled}}

      nil ->
        case awaiting_approval(state, phase_index, reason) do
          :paused ->
            pause_mid_phase(state, phase_spec, phase_index, worktree_record, reason)

          :not_applicable ->
            case emit_phase_failure(state, phase_spec, phase_index, reason) do
              :ok -> err
              {:error, lifecycle_reason} -> {:error, lifecycle_reason}
            end
        end
    end
  end

  # E8 (spike S2 NO-GO path): an agent that was denied tools is waiting on an
  # operator decision, not failed. Records a `tool.request` per denied tool and
  # pauses the run; `:not_applicable` (feature off, not a denial, or the request
  # could not be recorded) leaves the ordinary phase-failure path, so a denial is
  # never silently dropped.
  defp awaiting_approval(state, phase_index, reason) do
    case denied_tools(reason) do
      [_ | _] = tools -> request_approval_and_pause(state, phase_index, tools)
      nil -> :not_applicable
    end
  end

  # The workflow door's worker returns `{:error, %FailureCause{code: code}}` (so the
  # persisted reason keeps the provider's text) and the denial lives in `code`; the bare
  # `{:permission_denied, tools}` is what `RunResult.normalize/1` itself returns. Matching
  # only the bare tuple made this path unreachable from a real worker (live run
  # 2026-10-22: a claude phase denied `Write` failed instead of pausing).
  defp denied_tools(%FailureCause{code: code}), do: denied_tools(code)
  defp denied_tools({:permission_denied, [_ | _] = tools}), do: tools
  defp denied_tools(_reason), do: nil

  defp request_approval_and_pause(state, phase_index, tools) do
    context = %{run_id: state.run_id, project_id: project_id(state)}

    with true <- ForemanServer.Approvals.PhasePause.enabled?(),
         :ok <- ForemanServer.Approvals.PhasePause.request_and_pause(context, phase_index, tools) do
      :paused
    else
      false ->
        :not_applicable

      # Decided in flight (the agent was told): nothing left to ask, the ordinary
      # failure path reports the phase.
      {:error, :denied_in_flight} ->
        :not_applicable

      {:error, reason} ->
        Logger.warning(
          "RunExecutor #{state.run_id} phase #{phase_index} could not request approval: #{inspect(reason)}",
          run_id: state.run_id,
          phase_index: phase_index,
          operation: "run_executor.approval_request",
          outcome: "error"
        )

        :not_applicable
    end
  end

  # Commit the phase's partial work and stop the run paused (operator pause, or an
  # approval request waiting on the operator).
  defp pause_mid_phase(state, phase_spec, phase_index, worktree_record, reason) do
    case commit_phase_worktree(state, phase_spec, phase_index, worktree_record) do
      {:ok, _} ->
        :ok

      {:error, commit_reason} ->
        Logger.warning(
          "RunExecutor #{state.run_id} phase #{phase_index} pause commit failed: #{inspect(commit_reason)}",
          run_id: state.run_id,
          task_id: task_id(state),
          phase_index: phase_index,
          operation: "run_executor.pause",
          outcome: "error",
          reason: inspect(commit_reason)
        )
    end

    Logger.info(
      "RunExecutor #{state.run_id} phase #{phase_index} paused mid-execution: #{inspect(reason)}",
      run_id: state.run_id,
      task_id: task_id(state),
      phase_index: phase_index,
      operation: "run_executor.pause"
    )

    {:stopped, %{state | status: :paused}}
  end

  # ---------------------------------------------------------------------
  # Phase hooks. `Workflow.JobsiteObserver` calls these as the engine walks a
  # lowered phase; each takes and returns this executor's own state, so the
  # observer decides only WHEN each runs.
  # ---------------------------------------------------------------------

  # `PhaseStarted`, then the run's worktree: provisioned on the first phase,
  # re-entered on every later one with its `base_ref` refreshed to the shared
  # checkout's HEAD (what keeps the discovery gate scoped per phase). Returns
  # the worktree record, or `nil` for a workflow that disables its worktree.
  # A failure is the bare reason: the observer's `step_failed/4` emits
  # `phase.fail` for it, so a phase that failed to start is failed once.
  @doc false
  def phase_begin(state, phase_spec, index) do
    phase_index = phase_number(phase_spec, index)

    with {:ok, _} <- emit_phase_start(state, phase_spec, phase_index),
         {:ok, worktree_record} <- maybe_create_worktree(state, phase_index) do
      # The run's worktree, and the branch it writes to, are run-level facts:
      # `remember_run_worktree/2` makes the record reusable by every later
      # phase and `remember_worktree/2` retains the branch so `finalize_run/1`
      # can open a PR from run state rather than depending on the agent
      # printing a FOREMAN_BRANCH marker. There is deliberately no per-phase
      # cleanup: the worktree belongs to the run, so tearing it down at a phase
      # boundary would destroy the very checkout the next phase continues in.
      # Disk is reclaimed once, by `cleanup_run_worktree/2` in `finalize_run/1`,
      # and by the `RunDeleted` fan-out for runs that end some other way.
      with {:ok, state} <- snapshot_checkout(state, worktree_record) do
        {:ok,
         state
         |> Map.delete(:prior_worktree_discarded)
         |> remember_run_worktree(worktree_record)
         |> remember_worktree(worktree_record)
         |> load_run_worktrees(), worktree_record}
      end
    end
  end

  # foreman-koas6. The main checkout's status, taken once when the run's worktree is
  # provisioned and before any agent runs, is what `CheckoutGuard` compares the checkout
  # against at the run's end. An executor that finds the worktree already in its state was
  # resumed: it never saw the checkout before the earlier phases, so it records `nil`
  # (guard silent) rather than a snapshot that could blame the operator's edits. A workflow
  # that never declares a committing phase (`CheckoutGuard.expected?/1`) records `nil` too:
  # it was never expected to leave a commit, so an empty branch proves nothing.
  defp snapshot_checkout(state, record) do
    cond do
      Map.has_key?(state, :checkout_snapshot) ->
        {:ok, state}

      Map.has_key?(state, :run_worktree) ->
        {:ok, Map.put(state, :checkout_snapshot, nil)}

      is_map(record) and CheckoutGuard.expected?(Map.get(state, :phase_specs) || []) ->
        with {:ok, snapshot} <- CheckoutGuard.snapshot(record) do
          {:ok, Map.put(state, :checkout_snapshot, snapshot)}
        end

      is_map(record) ->
        {:ok, Map.put(state, :checkout_snapshot, nil)}

      true ->
        {:ok, state}
    end
  end

  # Everything the phase's agent dispatch needs, as the `launch` the Overwatch
  # runner executes. The plan subject is asserted first, so a subject-less
  # discovery phase never launches a worker at all.
  @doc false
  def phase_launch(state, phase_spec, index, worktree_record) do
    phase_index = phase_number(phase_spec, index)

    with :ok <- assert_plan_subject(state, phase_spec, phase_index) do
      prepare_agent_launch(state, phase_spec, index, phase_index, worktree_record)
    end
  end

  # The tail of a phase, after its commit: the phase PR record when it asks for
  # one, then the report's archive copy, then `PhaseCompleted`, then the executor
  # state that marks the phase done.
  @doc false
  def phase_finish(state, phase_spec, index, worktree_record, artifact_path) do
    phase_index = phase_number(phase_spec, index)

    with :ok <- assert_review_report_wellformed(artifact_path),
         :ok <- assert_agent_artifact_present(phase_spec, artifact_path),
         :ok <- commit_secondary_worktrees(state, phase_spec, phase_index),
         :ok <-
           maybe_record_phase_pr(state, phase_spec, phase_index, worktree_record, artifact_path),
         {:ok, artifact} <- __MODULE__.ArtifactTemplate.describe(artifact_path),
         :ok <- archive_report(state, phase_index, artifact),
         {:ok, new_phase_statuses} <- emit_phase_complete(state, phase_index, artifact) do
      {:ok,
       %{
         state
         | current_phase: index,
           status: :in_progress,
           completed: Enum.uniq((state.completed || []) ++ [index]),
           phase_statuses: new_phase_statuses
       }}
    end
  end

  # A review phase's report (`REVIEW*.md`, e.g. REVIEW_REPORT.md and REVIEW_CODERABBIT_REPORT.md) is
  # what the PR gate reads its findings from. It must be a usable report, or the phase fails here,
  # before the phase PR is requested or `PhaseCompleted` recorded, instead of completing with
  # `findings_absent` / `findings_malformed` on a PR that already exists (run-3527ff6d: a marker
  # followed by its JSON on one line). Other phases' artifacts are not inspected.
  #
  # The report is read ONCE, through the bounded `ReviewFindings.load/1` (4 MiB; non-regular files
  # are refused). Reasons:
  #   * `{:review_artifact_missing, path}`: no such file
  #   * `{:review_artifact_unreadable, path, posix}`: any other read failure (permission, a directory)
  #   * `{:review_artifact_empty, path}`: whitespace only
  #   * `{:review_findings_malformed, path, reason}`: the findings block is malformed, or the report
  #     is over the size bound (`:too_large`); `:legacy_format` is a malformed reason and fails too,
  #     so a run's own report cannot reach the PR gate in the old shape (the waivable
  #     `findings_legacy_format` remains for reports that already exist)
  #   * `{:review_risk_judgement_malformed, path, defect}`: the risk-judgement block is malformed
  #
  # NO block is not an error: a review that did not run writes none (the CodeRabbit prompt does
  # exactly that when its engine could not run), and `findings_absent` / `risk_missing` stay the
  # downstream evidence for it.
  defp assert_review_report_wellformed(artifact_path) when is_binary(artifact_path) do
    if review_artifact?(artifact_path) do
      case ReviewFindings.load(artifact_path) do
        {:ok, contents} ->
          if String.trim(contents) == "",
            do: {:error, {:review_artifact_empty, artifact_path}},
            else: assert_markers_wellformed(contents, artifact_path)

        {:malformed, :too_large} ->
          {:error, {:review_findings_malformed, artifact_path, :too_large}}

        {:error, {:unreadable, :enoent}} ->
          {:error, {:review_artifact_missing, artifact_path}}

        {:error, {:unreadable, reason}} ->
          {:error, {:review_artifact_unreadable, artifact_path, reason}}
      end
    else
      :ok
    end
  end

  defp assert_review_report_wellformed(_artifact_path), do: :ok

  # A report named `REVIEW*.md` (REVIEW_REPORT.md and REVIEW_CODERABBIT_REPORT.md alike).
  defp review_artifact?(artifact_path),
    do: artifact_path |> Path.basename() |> String.downcase() |> String.starts_with?("review")

  # Every OTHER agent phase's DECLARED artifact (`artifact:` in the workflow: PLAN.md, FIX_REPORT.md,
  # ASSESS_REPORT.md) must exist and hold something. `ArtifactTemplate.write` falls back to the agent's
  # final text when the agent wrote no file, so the artifact is empty only when the agent produced no text
  # at all (a turn that ended in an error, or said nothing), and the phase used to complete anyway
  # (foreman-n0td6: an empty PLAN.md shipped in a PR, and the fix phase then ran on nothing). It fails
  # here, before the phase PR and before `PhaseCompleted`, with `{:phase_artifact_missing |
  # :phase_artifact_empty, path}` or `{:phase_artifact_unreadable, path, posix}`. The check runs after the
  # commit step, so a failing phase leaves its empty report committed on the branch (as the review gate does).
  #
  # Only a `:prompt` phase has an agent: a `command:` or `bash:` phase may legitimately print nothing. A phase
  # that declares NO artifact is not checked either: its path is the default `phase-N.md` the harness fills
  # with the agent's final text, a report the workflow never asked for. Production specs always come through
  # `PhaseSpec.normalize/1`, which sets `:action` and `:artifact_template`; a spec without them (a hand-built
  # one in a test) is simply not an agent phase with a declared report.
  # Review artifacts keep their own reasons and checks (`assert_review_report_wellformed/1`). A
  # report over the 4 MiB read bound is plainly not empty, so it passes; the read is the bounded
  # `ReviewFindings.load/1`, never an unbounded `File.read`.
  defp assert_agent_artifact_present(phase_spec, artifact_path) when is_binary(artifact_path) do
    if phase_action(phase_spec) == :prompt and declared_artifact?(phase_spec),
      do: assert_declared_artifact_present(phase_spec, artifact_path),
      else: :ok
  end

  defp assert_agent_artifact_present(_phase_spec, _artifact_path), do: :ok

  # The shapes `resolve_path/3` accepts for a declared artifact: a non-empty string, or a map with a non-empty
  # `path` (atom or string key). Anything else resolves to the default `phase-N.md`, which declares nothing.
  defp declared_artifact?(phase_spec) do
    case phase_value(phase_spec, :artifact_template) do
      template when is_binary(template) ->
        template != ""

      template when is_map(template) ->
        match?(path when is_binary(path) and path != "", template[:path] || template["path"])

      _none ->
        false
    end
  end

  defp assert_declared_artifact_present(phase_spec, artifact_path) do
    if review_artifact?(artifact_path) do
      :ok
    else
      case ReviewFindings.load(artifact_path) do
        {:ok, contents} ->
          if String.trim(contents) == "",
            do: {:error, {:phase_artifact_empty, artifact_path}},
            else: assert_artifact_structure(phase_spec, artifact_path, contents)

        {:malformed, :too_large} ->
          :ok

        {:error, {:unreadable, :enoent}} ->
          {:error, {:phase_artifact_missing, artifact_path}}

        {:error, {:unreadable, reason}} ->
          {:error, {:phase_artifact_unreadable, artifact_path, reason}}
      end
    end
  end

  # foreman-oilgv: a phase on a bundled prompt (`fix-plan.md` -> PLAN.md, `fix.md` -> FIX_REPORT.md,
  # `assess.md` -> ASSESS_REPORT.md, ...) must carry EVERY section that prompt mandates (or the
  # prompt's sanctioned `Blocked:` artifact), or the phase fails with
  # `{:phase_artifact_malformed, path, {:missing_sections, names}}`. A custom prompt gets the presence
  # check only. Runs on the contents of the single bounded read above. See `ArtifactStructure`.
  # A report over the read bound never reaches here (`{:malformed, :too_large}` passes above).
  defp assert_artifact_structure(phase_spec, artifact_path, contents) do
    case ArtifactStructure.requirement_for(phase_value(phase_spec, :prompt)) do
      nil ->
        :ok

      requirement ->
        case ArtifactStructure.check(requirement, contents) do
          :ok -> :ok
          {:error, reason} -> {:error, {:phase_artifact_malformed, artifact_path, reason}}
        end
    end
  end

  defp assert_markers_wellformed(contents, artifact_path) do
    case ReviewFindings.parse(contents) do
      {:malformed, reason} ->
        {:error, {:review_findings_malformed, artifact_path, reason}}

      :absent ->
        assert_judgement_wellformed(contents, artifact_path)

      {:recorded, _record} ->
        assert_judgement_wellformed(contents, artifact_path)
    end
  end

  defp assert_judgement_wellformed(contents, artifact_path) do
    case PrRisk.parse_judgement(contents) do
      %{status: "malformed", defect: defect} ->
        {:error, {:review_risk_judgement_malformed, artifact_path, defect}}

      %{status: "absent"} ->
        :ok

      %{status: "recorded"} ->
        :ok
    end
  end

  # The report usually sits in the run's worktree, which is reclaimed after the run, so a copy
  # that outlives it is kept in the run's directory (`RunArtifacts.archive/5`, the one owner of
  # the path). It is written BEFORE `PhaseCompleted`: from the moment the projection records the
  # report, the archive copy exists too. It never fails the phase - the phase's work is done and
  # the copy is a read-model convenience - so a failure is a warning, never swallowed
  # (`RunArtifacts.warn_not_archived/4`). A report already inside the archive directory has no
  # copy to make. An unsafe run id is not an archive failure but a corrupted identity: it raises.
  defp archive_report(state, phase_index, artifact) do
    case RunArtifacts.archive(
           state.artifact_base,
           state.run_id,
           phase_index,
           artifact.path,
           artifact.sha256
         ) do
      {:ok, _archived_path} ->
        :ok

      :in_archive ->
        :ok

      {:error, reason} ->
        RunArtifacts.warn_not_archived(state.run_id, phase_index, artifact.path, reason)
    end
  end

  # The run's outcome, judged on the world rather than on the agent's exit: a run
  # whose frozen implementation context names a bead (`implement-trd-beads`) was
  # handed a Beads tree to finish, and `BeadsTreeCompletion` reads that tree. Any
  # other run has nothing to check. `Workflow.JobsiteObserver` calls this after
  # the LAST phase's commit and before that phase is recorded complete, so an
  # unfinished tree fails the phase — and with it the run and the task — through
  # `emit_phase_failure/4`, exactly as any other failed phase does.
  @doc false
  @spec verify_run_outcome(state(), String.t() | nil) :: :ok | {:error, FailureCause.t()}
  def verify_run_outcome(state, artifact_path) do
    with :ok <- verify_checkout_untouched(state) do
      BeadsTreeCompletion.verify(state.plan_context || %{}, artifact_path)
    end
  end

  # foreman-koas6: an empty run branch while the main checkout gained files means the worker
  # wrote into the checkout instead of the worktree. See `CheckoutGuard` for what is and is
  # not detected.
  defp verify_checkout_untouched(state) do
    case {Map.get(state, :checkout_snapshot), Map.get(state, :run_worktree)} do
      {%CheckoutGuard{} = snapshot, %{} = record} -> CheckoutGuard.verify(snapshot, record)
      _ -> :ok
    end
  end

  defp emit_phase_start(state, phase_spec, phase_index) do
    phase_id = Identity.phase_id(state.run_id, phase_index)

    payload =
      %{
        run_id: state.run_id,
        phase_id: phase_id,
        index: phase_index,
        name: Map.get(phase_spec, :name),
        attempt: 1,
        artifact_template: Map.get(phase_spec, :artifact_template) || %{},
        input_artifacts: phase_input_artifacts(state.run_id, phase_index),
        execution_profile: launch_execution_profile(state, phase_index)
      }
      |> Map.merge(
        ForemanServer.Workflow.StallPolicy.payload_fields(Map.get(phase_spec, :stall_detection))
      )
      |> maybe_put_discard(state)

    dispatch_system(
      "phase.start",
      payload,
      state.run_id,
      phase_id,
      "phase:#{state.run_id}:#{phase_id}"
    )
  end

  # The backend a run's launches use: the host, or the docker sandbox when the workflow declares
  # `sandbox: docker`. The value is `ExecutionProfile`'s, not named here.
  # The host paths a docker launch bind-mounts: the run's worktree (the sandbox mounts nothing else).
  defp sandbox_mounts(%{run_worktree: %{worktree_path: path}}) when is_binary(path), do: [path]
  defp sandbox_mounts(_state), do: []

  defp launch_backend(%{sandbox: "docker"}), do: ExecutionProfile.docker_backend()
  defp launch_backend(_state), do: ExecutionProfile.host_backend()

  # What this launch's backend enforces, recorded on `PhaseStarted`. The backend value is
  # `ExecutionProfile`'s, not named here. Cleanup follows the workflow's
  # `worktree:` block (a run whose workflow disables it has no worktree).
  defp launch_execution_profile(state, phase_index) do
    cleanup =
      case state.worktree_spec do
        %{enabled: false} ->
          :none

        spec ->
          case worktree_cleanup(spec || %{}) do
            {:ok, cleanup} -> cleanup
            {:error, {:worktree_cleanup_invalid, other}} -> other
          end
      end

    launch_backend(state)
    |> ExecutionProfile.resolve(
      mounts: sandbox_mounts(state),
      cleanup: cleanup,
      skill: state |> Map.get(:skill_verdicts, %{}) |> Map.get(phase_index)
    )
    |> ExecutionProfile.to_map()
  end

  # The artifact references a phase starts from. A phase reads one input at most:
  # the artifact the PREVIOUS phase (`number - 1`) recorded on `PhaseCompleted`,
  # which `CommandRouter.dispatch/2` has already folded into the projection when
  # the next phase starts. Phase 1, and a phase whose predecessor recorded no
  # artifact, has none: `[]`. `index` is the position in the list, from 0.
  defp phase_input_artifacts(_run_id, number) when number <= 1, do: []

  defp phase_input_artifacts(run_id, number) do
    source_phase = Identity.phase_id(run_id, number - 1)

    run_id
    |> ProjectionStore.phases_for_run()
    |> Enum.find(&(&1.phase_id == source_phase))
    |> case do
      %{artifact: %{path: path, sha256: sha256}} when is_binary(path) and is_binary(sha256) ->
        [%{index: 0, source_phase: source_phase, path: path, sha256: sha256}]

      _ ->
        []
    end
  end

  @default_activation_timeout_ms 30_000

  # A phase whose output is DISCOVERED rather than named must have been told
  # what to write about, or discovery captures a document on whatever
  # subject the agent inferred from the repository and the run reports
  # success for an irrelevant deliverable. Three consecutive live runs
  # (run-d6cdefe6…, run-dda35390…, run-3da49f9e…) produced a PRD about the
  # same unrelated topic from three different task descriptions, which the
  # old filename gate caught only by accident.
  #
  # The check is on `plan_subject_env/1` — the single expression that puts
  # `FOREMAN_TASK_TITLE` into the dispatched env — so "asserted" and
  # "delivered" are the same value, not two computations that can drift. It
  # runs before the heartbeat lease so a subject-less phase never launches a
  # worker at all.
  defp assert_plan_subject(state, phase_spec, phase_index) do
    key = Map.get(phase_spec, :required_file)

    cond do
      PlanContext.document_dir(key) == nil -> :ok
      Map.has_key?(plan_subject_env(state), "FOREMAN_TASK_TITLE") -> :ok
      true -> {:error, {:plan_subject_missing, phase_index, key}}
    end
  end

  # Everything `dispatch_agent` used to compute before it launched a worker, as
  # the `launch` map `Exec.Runners.Overwatch` dispatches from (its moduledoc
  # lists the keys). It stays here because every value derives from run state:
  # the request and rendered prompt, the 13-variable env, the FailurePolicy
  # deadline, and the heartbeat lease's identity.
  #
  # TRD-076: the lease key is `<workflow>-<task>-<phase>`; the runner holds the
  # lease for exactly the span of the dispatch, so the key stays `started` (or
  # moves `ambiguous` on expiry) whether the agent completes, crashes or hangs.
  # TRD-077: `task_id` rides along so crash recovery can look the run up without
  # parsing the key.
  #
  # LGC-T002 / JHA-T002: the dispatch goes through `Overwatch.start_phase` (in
  # the runner) so the supervised worker emits
  # WorkerStarted/WorkerHeartbeat/WorkerExited via CommandRouter. Without that
  # the run sits in awaiting_worker forever (WorkerStarted is the only
  # transition trigger).
  defp prepare_agent_launch(state, phase_spec, index, phase_index, worktree_record) do
    # One resolution of the project's environment feeds both the delivered env
    # and the redaction list, so they cannot disagree (E4-S1).
    with {:ok, resolved} <- project_env(state),
         steering = steering_messages(state, phase_spec),
         {:ok, launch} <-
           build_agent_launch(
             state,
             phase_spec,
             index,
             phase_index,
             worktree_record,
             resolved,
             steering
           ),
         # Only a successfully built launch consumes the messages: a failed
         # build leaves them queued for the next attempt.
         :ok <- consume_steering(state, steering) do
      {:ok, launch}
    end
  end

  @steering_heading "## Operator message(s) received while you were paused"

  # E6-S4 operator steering. The projection is the durable queue
  # (`RunSteerQueued` minus `RunSteerConsumed`) and is the ONLY source read
  # here. `RunControl`'s mailbox is a cache wiped on every terminate/resume and
  # refilled one message at a time by the Dispatcher, so it can be partial: a
  # non-empty cache that omitted an older pending message (or its approval
  # override) would silently drop it from the launch. Command phases never see
  # a prompt, so they neither inject nor consume.
  defp steering_messages(state, phase_spec) do
    pending =
      state.run_id
      |> ProjectionStore.pending_steering()
      |> Enum.map(&Map.take(&1, [:message_id, :text, :approval_mode_override]))

    # A command phase has no prompt to carry operator text, but an approval's
    # `approval_mode_override` still applies to its driver opts: only those
    # messages are taken (and consumed) there.
    if phase_action(phase_spec) == :command,
      do: Enum.filter(pending, &Map.get(&1, :approval_mode_override)),
      else: pending
  end

  defp append_steering_block(prompt, []), do: prompt

  defp append_steering_block(prompt, messages) do
    prompt <> "\n\n" <> @steering_heading <> "\n\n" <> Enum.map_join(messages, "\n\n", & &1.text)
  end

  defp consume_steering(_state, []), do: :ok

  defp consume_steering(state, messages) do
    message_ids = Enum.map(messages, & &1.message_id)

    case CommandGateway.dispatch_system(%{
           type: "run.steer.consume",
           command_id:
             "run_executor:steer-consume:#{state.run_id}:#{:erlang.phash2(message_ids)}",
           aggregate_id: "run:#{state.run_id}",
           payload: %{run_id: state.run_id, message_ids: message_ids}
         }) do
      {:ok, _} ->
        RunControl.drain_messages(state.run_id, message_ids)

        # Message text is operator-supplied free text: log ids and count only.
        Logger.info(
          "RunExecutor #{state.run_id} injected #{length(message_ids)} operator steering message(s)",
          run_id: state.run_id,
          operation: "run_executor.steer_consume"
        )

        :ok

      {:error, reason} ->
        {:error, {:steer_consume_failed, reason}}
    end
  end

  defp build_agent_launch(
         state,
         phase_spec,
         index,
         phase_index,
         worktree_record,
         resolved,
         steering
       ) do
    state = with_run_worktrees(state, worktree_record)

    # The launch's ONE `ProjectContext.build/1`: the prompt template variables, the
    # command template, `ProjectContext.deliver/3` and the `PhaseContextRecorded`
    # record all take this value, so the recorded hash describes the text the prompt
    # used and the agent received.
    context_bundle = project_context_bundle(state, :warning)
    request = build_request(state, phase_spec, phase_index, worktree_record, context_bundle)

    # Decided before anything is recorded or written for the launch: a fork that cannot be honoured
    # fails the phase here, it never starts a blank agent (`fork_for_launch/3`).
    #
    # The record is dispatched before the agent starts. A record that cannot be
    # appended fails the launch (the error reaches the phase as any launch failure):
    # a phase must not run on context nobody can later inspect.
    with {:ok, fork} <-
           session_for_launch(state, index, JidoHarness.request_provider(request)),
         :ok <- record_project_context(state, phase_index, context_bundle) do
      build_agent_launch(
        state,
        phase_spec,
        index,
        phase_index,
        worktree_record,
        resolved,
        steering,
        request,
        fork,
        context_bundle
      )
    end
  end

  defp build_agent_launch(
         state,
         phase_spec,
         index,
         phase_index,
         worktree_record,
         resolved,
         steering,
         request,
         fork,
         context_bundle
       ) do
    prompt_steering = if phase_action(phase_spec) == :command, do: [], else: steering
    request = %{request | prompt: append_steering_block(request.prompt, prompt_steering)}

    prompt =
      case phase_action(phase_spec) do
        :command ->
          render_command_template(
            phase_value(phase_spec, :command),
            state,
            phase_spec,
            index,
            context_bundle
          ) ||
            request.prompt

        _ ->
          request.prompt
      end

    # `ProjectContext.deliver/3` picks system prompt vs prompt prefix by provider
    # capability.

    {context_system_text, prompt} =
      ProjectContext.deliver(
        context_bundle && context_bundle.system_text,
        JidoHarness.request_provider(request),
        prompt
      )

    log_project_context(state, context_bundle)
    ForemanServer.Review.Capture.put_run_project_context(state.run_id, context_bundle)

    task_type = phase_spec_name(phase_spec)
    policy = AgentRuntime.FailurePolicy.resolve(task_type, phase_timeout_opts(phase_spec))
    timeout_ms = Map.fetch!(policy, :timeout_ms)

    %ModelResolution{model: model} = resolution = resolve_phase_model(phase_spec, state)
    cwd = working_directory_for(state, worktree_record)

    log_phase_model(
      state,
      phase_spec,
      phase_index,
      JidoHarness.request_provider(request),
      resolution
    )

    foreman_env =
      foreman_env(state, worktree_record, artifact_path_for(state, phase_spec, index), model)

    # `FOREMAN_*` always wins: `ProjectEnvironment.resolve/2` refuses a project
    # that stores a reserved name, so no project key can reach this merge.
    env =
      resolved.env
      |> Map.merge(ForemanServer.Library.env(project_id(state)))
      |> Map.merge(foreman_env)
      |> maybe_put_pi_child_marker(JidoHarness.request_provider(request))

    {:ok,
     %{
       run_id: state.run_id,
       phase_index: phase_index,
       phase: Map.put(request, :phase_id, Identity.phase_id(state.run_id, phase_index)),
       deadline_ms: OverwatchRunner.deadline_from(timeout_ms),
       activation_timeout_ms: @default_activation_timeout_ms,
       lease: %{
         key: "#{workflow_prefix_for(state)}-#{task_id(state)}-#{phase_index}",
         budget_ms: OverwatchRunner.lease_budget(timeout_ms),
         task_id: task_id(state)
       },
       driver_opts: fn remaining_ms ->
         [timeout: remaining_ms, await_timeout: remaining_ms, cwd: cwd]
         |> maybe_put_driver_model(model)
         |> maybe_put_driver_effort(state, request)
         |> append_system_prompt(context_system_text)
         |> maybe_put_command_phase_inbox_system_prompt(state, phase_spec)
         |> maybe_put_approval_mode(phase_spec, steering)
         |> maybe_put_inflight_permission(
           state,
           state.run_id,
           JidoHarness.request_provider(request)
         )
         |> maybe_put_add_dirs(state, JidoHarness.request_provider(request))
         |> put_fork(fork)
         |> LiveSteer.put_driver_opts(JidoHarness.request_provider(request))
       end,
       launch_opts: [
         prompt_path: materialize_prompt(state, phase_index, prompt),
         provider: JidoHarness.request_provider(request),
         prompt: prompt,
         project_id: project_id(state),
         task_id: task_id(state),
         env_map: env,
         secrets: resolved.secrets
       ]
     }}
  end

  # `adopt --continue --fork`: the task carries the provider session its run forks
  # (`TaskCreated.fork_provider` / `fork_session_id`, validated by `ForkSession.validate/2` when the
  # task was created). Only the run's FIRST phase launches from it (index 0): later phases start
  # their own sessions like any phase, and a crash-resumed run that restarts past phase 0 does not
  # fork again. A phase whose provider is not the session's cannot fork it: the run fails here, loudly,
  # instead of starting a blank agent for a thread that claims to continue one.
  defp fork_for_launch(%{task: task}, 0, provider) do
    case {Map.get(task, :fork_provider), Map.get(task, :fork_session_id)} do
      {nil, nil} ->
        {:ok, nil}

      {fork_provider, session_id} when is_binary(fork_provider) and is_binary(session_id) ->
        if to_string(provider) == fork_provider,
          do: {:ok, ForkSession.harness_options(fork_provider, session_id)},
          else: {:error, {:fork_provider_mismatch, fork_provider, to_string(provider)}}
    end
  end

  defp fork_for_launch(_state, _index, _provider), do: {:ok, nil}

  # Which provider session the phase starts from, if any: a FORK of the task's session
  # (`fork_for_launch/3`) or an explicit RESUME (`resume_for_launch/3`). Both are only for
  # the run's first phase and both refuse to launch rather than start a blank agent, so
  # asking for both is refused too: one phase has one session.
  defp session_for_launch(state, index, provider) do
    with {:ok, fork} <- fork_for_launch(state, index, provider),
         {:ok, resume} <- resume_for_launch(state, index, provider) do
      case {fork, resume} do
        {nil, resume} -> {:ok, resume}
        {fork, nil} -> {:ok, fork}
        {_fork, _resume} -> {:error, :fork_and_resume_session}
      end
    end
  end

  # A run started to CONTINUE a provider session (`state.resume_session`, `{provider, id}`,
  # handed over by whoever starts the run; the PR fix follow-up run is its user): the first
  # phase launches with that session's id as a plain harness resume, in place, which for pi
  # needs the same working directory (`ForkSession` moduledoc). Unlike a fork, a resume
  # writes to the source session, so it is only valid when nothing else runs it.
  #
  # The session is checked like a fork's (`ForkSession.validate/2`: closed provider list,
  # id safe to become a CLI argument) and must be the phase's own provider: a mismatch is a
  # failed launch, never a blank agent for a run that claims to continue a thread.
  defp resume_for_launch(%{resume_session: {provider, session_id}}, 0, phase_provider)
       when is_binary(provider) and is_binary(session_id) do
    with :ok <- ForkSession.validate(provider, session_id) do
      if to_string(phase_provider) == provider,
        do: {:ok, {session_id, %{}}},
        else: {:error, {:resume_provider_mismatch, provider, to_string(phase_provider)}}
    end
  end

  defp resume_for_launch(_state, _index, _provider), do: {:ok, nil}

  defp put_fork(driver_opts, nil), do: driver_opts

  defp put_fork(driver_opts, {session_id, provider_options}) do
    driver_opts
    |> Keyword.update(:provider_options, provider_options, &Map.merge(&1, provider_options))
    |> then(fn opts ->
      if is_binary(session_id),
        do: Keyword.put(opts, :provider_session_id, session_id),
        else: opts
    end)
  end

  # A phase's `approval_mode:` is the harness's tool-approval mode. Absent
  # leaves the harness default, which for Claude is interactive — an
  # unattended agent then cannot write a file and reports itself blocked while
  # the run completes. `Interpreter` validates the value at load; this match is
  # total over exactly those strings, so anything else raises (AGENTS.md 5.2)
  # and no atom is minted from caller input.
  #
  # E8: a steering message consumed by this launch may carry an
  # `approval_mode_override` (an operator approved a tool the agent was denied).
  # It replaces the phase's mode for THIS launch only: the message is consumed
  # with the launch, so the next phase builds its opts without it.
  defp maybe_put_approval_mode(driver_opts, phase_spec, steering) do
    case steering_override(steering) || Map.get(phase_spec, :approval_mode) do
      nil ->
        driver_opts

      name ->
        {:ok, mode} = ForemanServer.Exec.Agent.parse_approval_mode(name)
        Keyword.put(driver_opts, :approval_mode, mode)
    end
  end

  # In-flight approvals (bead foreman-exofh): a claude phase whose effective
  # `approval_mode` is `:prompt` routes each permission prompt to Foreman's
  # permission tool instead of having headless claude deny it, so the operator can
  # answer while the call is blocked and the session carries on. Any other provider
  # (pi has no per-call approvals) or mode, an unknown endpoint URL, or a claude CLI that
  # does not know the flag (`Inflight.claude_options/1` is `nil`) leaves the E8 phase-pause
  # path untouched.
  # A sandboxed run never asks in flight: the permission wrapper and the sandbox shim
  # both need the harness `cli_path`, so its phases keep the pause-and-re-run path.
  defp maybe_put_inflight_permission(driver_opts, %{sandbox: sandbox}, _run_id, _provider)
       when is_binary(sandbox),
       do: driver_opts

  defp maybe_put_inflight_permission(driver_opts, _state, run_id, :claude) do
    with :prompt <- Keyword.get(driver_opts, :approval_mode),
         true <- ForemanServer.Approvals.Config.inflight?(),
         options when is_list(options) <- ForemanServer.Approvals.Inflight.claude_options(run_id) do
      Keyword.merge(driver_opts, options)
    else
      _not_applicable -> driver_opts
    end
  end

  defp maybe_put_inflight_permission(driver_opts, _state, _run_id, _provider), do: driver_opts

  # The latest override wins when several approvals queued before one resume.
  defp steering_override(steering) do
    steering
    |> Enum.map(&Map.get(&1, :approval_mode_override))
    |> Enum.reject(&is_nil/1)
    |> List.last()
  end

  # Write the prompt to a deterministic path under the run's artifact
  # directory. WorkerStarted requires prompt_path as an @enforce_key,
  # but the Jido path keeps the prompt as a string — we materialize it
  # so the supervised worker (and any downstream tooling) can read it.
  # Same path on retries, so the file is overwritten, not duplicated.
  defp materialize_prompt(state, phase_index, prompt) do
    base = state.artifact_base || File.cwd!()
    path = Path.join([base, state.run_id, "phase-#{phase_index}-prompt.md"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, prompt)
    path
  end

  defp project_id(state) do
    Map.get(state.task, :project_id) || Map.get(state.task, "project_id")
  end

  # A task with no project has no project env (documented: unscoped runs).
  # A project id that is present but not a non-empty binary would otherwise
  # launch the agent with no env and no redaction secrets, silently.
  defp project_env(state) do
    case project_id(state) do
      nil -> {:ok, %{env: %{}, secrets: []}}
      id when is_binary(id) and id != "" -> resolve_project_env(id)
      other -> {:error, {:invalid_project_id, other}}
    end
  end

  # A project persisted before env validation can hold a value that cannot be
  # stringified (e.g. a map); `to_string/1` then raises. Only that conversion
  # error is converted, so the phase fails through the normal bounded path.
  defp resolve_project_env(project_id) do
    ForemanServer.ProjectEnvironment.resolve(project_id)
  rescue
    Protocol.UndefinedError -> {:error, {:invalid_project_env, project_id}}
  end

  # Strip `-trd` suffix from workflow type so both `implement-trd` and
  # `implement-trd-beads` produce the same prefix (`implement`).
  defp workflow_prefix_for(state) do
    type =
      Map.get(state.task, :workflow_type) || Map.get(state.task, "workflow_type") ||
        Map.get(state.task, :workflow_name) || Map.get(state.task, "workflow_name") || "unknown"

    type |> to_string() |> String.replace(~r/-trd$/, "")
  end

  defmodule ArtifactTemplate do
    @moduledoc """
    Renders phase output to a file using the phase's `artifact_template`
    (defaults to a deterministic path under the run directory).
    """

    @spec path(map(), map(), pos_integer()) :: String.t()
    def path(state, phase_spec, index) do
      resolve_path(state, phase_spec, index)
    end

    @doc """
    Writes `output` to the phase's artifact path.

    With `baseline: {:snapshot, fingerprint}` (the value `fingerprint/3` gave
    just before the agent launched), a non-empty file at that path whose
    content differs from that snapshot is KEPT instead of replaced: the agent
    wrote it. The agent's own report is richer than its final chat message,
    and the review phases put the machine-read findings block in that report;
    writing the chat message over it destroyed the block (every PR then read
    `findings_absent`). A file identical to the snapshot is a leftover from an
    earlier attempt or phase and is overwritten as before. Comparing content,
    not mtimes, keeps a file a checkout just touched from passing as new.
    """
    @spec write(map(), map(), pos_integer(), term(), keyword()) ::
            {:ok, String.t()} | {:error, term()}
    def write(state, phase_spec, index, output, opts \\ []) do
      path = resolve_path(state, phase_spec, index)

      if written_by_agent?(path, Keyword.get(opts, :baseline)) do
        {:ok, path}
      else
        File.mkdir_p!(Path.dirname(path))

        case File.write(path, render(output)) do
          :ok -> {:ok, path}
          {:error, _} = error -> error
        end
      end
    end

    @doc """
    The content fingerprint of the phase's artifact path right now: the SHA-256
    of a non-empty regular file, `nil` when there is no such file. Taken before
    the agent launches, it is the baseline `write/5` compares against.
    """
    @spec fingerprint(map(), map(), pos_integer()) :: String.t() | nil
    def fingerprint(state, phase_spec, index),
      do: state |> resolve_path(phase_spec, index) |> file_fingerprint()

    defp written_by_agent?(_path, nil), do: false

    defp written_by_agent?(path, {:snapshot, before}) do
      case file_fingerprint(path) do
        nil -> false
        current -> current != before
      end
    end

    # A path that is missing, empty, not a regular file or unreadable reads as "no file". Nothing is
    # hidden by that: `write/5` then writes the final message, and a path it cannot write (a
    # directory, no permission) fails there with the File error.
    defp file_fingerprint(path) do
      with {:ok, %File.Stat{type: :regular, size: size}} when size > 0 <- File.stat(path),
           {:ok, contents} <- File.read(path) do
        ForemanServer.Identity.sha256(contents)
      else
        _ -> nil
      end
    end

    @spec describe(String.t()) ::
            {:ok, %{path: String.t(), sha256: String.t(), bytes: non_neg_integer()}}
            | {:error, term()}
    def describe(path) when is_binary(path) do
      case File.read(path) do
        {:ok, contents} ->
          {:ok,
           %{
             path: path,
             sha256: ForemanServer.Identity.sha256(contents),
             bytes: byte_size(contents)
           }}

        {:error, _} = error ->
          error
      end
    end

    defp render(output) when is_binary(output), do: output
    defp render(output), do: inspect(output)

    defp resolve_path(state, phase_spec, index) do
      case phase_template(phase_spec) do
        nil ->
          default_path(state, index)

        "" ->
          default_path(state, index)

        path when is_binary(path) ->
          expand(path, state)

        template when is_map(template) ->
          case template[:path] || template["path"] do
            nil -> default_path(state, index)
            "" -> default_path(state, index)
            path when is_binary(path) -> expand(path, state)
          end
      end
    end

    defp phase_template(phase_spec) do
      Map.get(phase_spec, :artifact_template)
    end

    defp expand(path, state) do
      String.replace(path, "{run_id}", state.run_id)
      |> String.replace("{task_id}", task_id_of(state))
      |> String.replace("{run.id}", state.run_id)
      |> String.replace("{task.id}", task_id_of(state))
      |> String.replace("{task.projectReportsDir}", project_reports_dir(state))
      |> String.replace("{reportDir}", project_reports_dir(state))
    end

    defp project_reports_dir(state) do
      Path.join([working_directory_of(state), "docs", "reports", "foreman-#{task_id_of(state)}"])
    end

    # The run's own checkout first: the report is then committed on the run
    # branch with the phase's work. Without a worktree, the task's directory,
    # then the registered project's path. `File.cwd!/0` is the server's cwd,
    # which for a task created by BeadsWatcher (no `working_directory`) put the
    # report inside the Foreman repo itself, under the wrong project.
    defp working_directory_of(state) do
      case run_worktree_path(state) || task_directory(state.task) ||
             registered_project_path(state.task) do
        dir when is_binary(dir) -> dir
        nil -> File.cwd!()
      end
    end

    defp run_worktree_path(state) do
      case Map.get(state, :run_worktree) do
        %{worktree_path: path} when is_binary(path) and path != "" -> path
        _ -> nil
      end
    end

    defp task_directory(task) do
      case Map.get(task, :working_directory) || Map.get(task, "working_directory") ||
             Map.get(task, :source_repo_path) || Map.get(task, "source_repo_path") do
        dir when is_binary(dir) and dir != "" -> dir
        _ -> nil
      end
    end

    defp registered_project_path(task) do
      with id when is_binary(id) and id != "" <-
             Map.get(task, :project_id) || Map.get(task, "project_id"),
           %{} = projection <- ForemanServer.ProjectionStore.project_projection(id),
           path when is_binary(path) and path != "" <-
             Map.get(projection, :path) || Map.get(projection, "path") do
        path
      else
        _ -> nil
      end
    end

    defp default_path(state, index) do
      Path.join([state.artifact_base, state.run_id, "phase-#{index}.md"])
    end

    defp task_id_of(state) do
      Map.get(state.task, :task_id) || Map.get(state.task, "task_id") || "unknown"
    end
  end

  # Returns {:ok, new_phase_statuses} with the completion tracked.
  defp emit_phase_complete(state, phase_index, artifact) do
    phase_id = Identity.phase_id(state.run_id, phase_index)

    payload = %{
      run_id: state.run_id,
      phase_id: phase_id,
      index: phase_index,
      artifact_path: artifact.path,
      artifact_sha256: artifact.sha256,
      artifact_bytes: artifact.bytes
    }

    # Record this phase's completion on the run before advancing.
    new_phase_statuses = Map.put(state.phase_statuses, phase_index, :completed)

    case dispatch_system(
           "phase.complete",
           payload,
           state.run_id,
           phase_id,
           "phase:#{state.run_id}:#{phase_id}"
         ) do
      {:ok, _} -> {:ok, new_phase_statuses}
      {:error, _} = err -> err
    end
  end

  @doc false
  def emit_phase_failure(state, phase_spec, phase_index, reason) do
    Logger.warning(
      "RunExecutor phase #{phase_index} (#{phase_spec_name(phase_spec)}) failed: #{FailureCause.render(reason)}"
    )

    phase_id = Identity.phase_id(state.run_id, phase_index)

    fail_payload = %{
      run_id: state.run_id,
      phase_id: phase_id,
      index: phase_index,
      reason: FailureCause.render(reason)
    }

    # A failed phase is a failed run: no later phase can satisfy the
    # workflow contract, and downstream consumers (projection,
    # task.retry, BootReconciliation) all key off `run.terminal?`.
    #
    # Dispatch order matters, twice over:
    #
    #   * The task provider's `fail` (Beads: `br update --status blocked` under the
    #     epic DB's `BeadsDbLease`) runs BEFORE `run.fail`. `RunFailed` makes the
    #     Dispatcher release this run's lease (`terminate_lease/2`); published first,
    #     that release races the provider's own acquire and, landing after it,
    #     strands the call until `:lease_timeout` - the bead is never handed back and
    #     the task stays `in_progress` (foreman-echpv). The attempt's outcome never
    #     gates the run: it is returned as a value (`attempt_task_fail/4` does not
    #     raise) and `run.fail` follows whatever it was.
    #   * `run.fail` happens before the task-LEVEL failure (`task.execution_fail`)
    #     so the run flips terminal even if that dispatch surfaces a transport error
    #     - a nonterminal run blocks retry.
    #
    # The Run aggregate's `reject_terminal_mutation` returns
    # `{:error, {:run_terminal, _}}` for an already-terminal run, so
    # this is idempotent w.r.t. supervisor reentry / duplicates.
    provider_attempt = attempt_task_fail(state, phase_spec, phase_index, reason)

    with {:ok, _} <-
           dispatch_system(
             "phase.fail",
             fail_payload,
             state.run_id,
             phase_id,
             "phase:#{state.run_id}:#{phase_id}"
           ),
         :ok <- emit_run_failure(state, reason),
         :ok <- finish_task_failure(state, reason, provider_attempt) do
      :ok
    else
      {:error, {:provider_fail_not_attempted, refusal}} = error ->
        Logger.error(
          "RunExecutor #{state.run_id} task-provider fail for #{phase_id} was not attempted: " <>
            "effect recovery refused it (#{inspect(refusal)}); the run still failed"
        )

        error

      {:error, reason} ->
        Logger.error(
          "RunExecutor phase.fail dispatch for #{state.run_id}/#{phase_id} failed: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # Strict `run.fail` emission from `emit_phase_failure/4`:
  #   * `:ok` → aggregate accepted, run flipped terminal.
  #   * `{:error, {:run_terminal, _status}}` → already terminal from a
  #     prior supervisor / restart / BootReconciliation path; the
  #     terminal-fail invariant is satisfied, treat as success.
  #   * any other `{:error, reason}` (`:timeout`, dispatcher down,
  #     EventStore transport error, …) is propagated so the caller
  #     can surface a diagnostic. NOTE: `RunSupervisor` uses
  #     `restart: :transient`, so the executor's `:normal` exit
  #     after phase failure will NOT trigger an automatic restart;
  #     a propagated run-fail error keeps the diagnosis visible
  #     rather than silently logging it.
  defp emit_run_failure(state, reason) do
    case dispatch_run_fail(state, reason) do
      :ok ->
        :ok

      {:error, {:run_terminal, _status}} ->
        :ok

      {:error, dispatch_reason} ->
        {:error, {:run_fail_dispatch_deferred, dispatch_reason}}
    end
  end

  # TRD-016: Verify complete/3 fires on run success
  # This function is called when all phases complete successfully (from start_phase_at_index,
  # when Enum.at returns nil, indicating no more phases).
  # `maybe_complete_task/1` (line 1289) calls the TaskProvider.complete/3 to mark the run complete.
  # Confirmed: complete is called after all phases succeed, before finalization.
  defp finalize_run(state) do
    Logger.info("RunExecutor #{state.run_id} finalize_run: maybe_complete_task")

    with :ok <- maybe_complete_task(state),
         :ok <- publish_followup(state) do
      Logger.info("RunExecutor #{state.run_id} finalize_run: attempting auto-pr")

      # After AutoPR, never before: the worktree is the checkout AutoPR pushes
      # from. Reclaiming it earlier is what the old per-phase `after` clause
      # did, and it deleted the work before anything could propose it.
      _ = finalize_repo_prs_and_cleanup(state)

      Logger.info("RunExecutor #{state.run_id} finalize_run: dispatch_run_complete")

      case dispatch_run_complete(state) do
        {:ok, _} ->
          Logger.info("RunExecutor #{state.run_id} finalize_run: dispatched run.complete")
          {:ok, %{state | status: :completed}}

        {:error, reason} = err ->
          Logger.error(
            "RunExecutor #{state.run_id} finalize_run: dispatch_run_complete returned: #{inspect(reason)}"
          )

          err
      end
    else
      {:error, reason} = err ->
        Logger.error(
          "RunExecutor #{state.run_id} finalize_run: completion or publish returned: #{inspect(reason)}"
        )

        err
    end
  end

  # A follow-up run publishes its work by pushing the branch it is attached to: a plain `git push`
  # of that one branch, which the remote refuses unless it is a fast-forward, so nothing is ever
  # forced. It opens no PR (the PR exists) and any other run is untouched.
  defp publish_followup(state) do
    with branch when is_binary(branch) <- followup_attach_branch(state),
         %{push: true} <- Map.get(state.task, :followup),
         %{worktree_path: path, branch: ^branch} <- Map.get(state, :run_worktree) do
      case ForemanServer.Exec.Git.push(path, "origin", branch) do
        :ok -> :ok
        {:error, error} -> {:error, {:followup_push_failed, branch, error.message}}
      end
    else
      _ -> :ok
    end
  end

  defp finalize_repo_prs_and_cleanup(state) do
    results = if followup_attach_branch(state), do: [], else: finalize_repo_prs(state)
    _ = cleanup_run_worktree(state, :success, pr_failed_repo_ids(results))
    results
  end

  # One PR per touched repository, the primary first. A repository's failure
  # never stops the others: results are collected as
  # `[{repo_id, :noop | {:ok, url} | {:error, reason}}]`. The primary keeps the
  # executor-state path (completion artifact, task metadata) exactly as a
  # single-repository run always had it; every other repository goes through
  # `RepoPr`, which builds its context from projections.
  defp finalize_repo_prs(state) do
    primary_id = primary_repo_id(state)

    others =
      state
      |> with_run_worktrees(Map.get(state, :run_worktree))
      |> secondary_run_worktrees()

    # A multi-repo run may be finalised again (a crash between repositories):
    # a PR already on record is reused, never opened twice. A single-repo run
    # keeps its original behaviour untouched.
    primary_result =
      case {others, ProjectionStore.pr_association(state.run_id)} do
        {[_ | _], {:ok, %{pr_url: url}}} when is_binary(url) ->
          head = reviewed_head(state)
          signal_pr_ready(state, url)
          record_review_findings(state, url, head)
          {:ok, url}

        _ ->
          finalize_primary_pr(state)
      end

    secondaries =
      Enum.map(others, fn %{repo_id: repo_id} ->
        {repo_id, RepoPr.finalize(state.run_id, repo_id)}
      end)

    results = [{primary_id, primary_result} | secondaries]

    if secondaries != [] do
      RepoPr.cross_link(state.run_id, results)

      # A repository whose PR failed is recorded (the run still completes) so the
      # operator can `run.pr.retry` it. Single-repository runs record nothing new.
      for {repo_id, {:error, reason}} <- results do
        RepoPr.record_failure(state.run_id, repo_id, reason)
      end
    end

    results
  end

  defp finalize_primary_pr(state) do
    # The reviewed head is taken BEFORE AutoPR/PhasePR push: the local tip of the run branch.
    head = reviewed_head(state)
    result = maybe_auto_pr(state)

    case result do
      :noop ->
        Logger.info(
          "RunExecutor #{state.run_id} finalize_run: no auto-pr (branch has no new commits)"
        )

      {:ok, pr_url} ->
        Logger.info("RunExecutor #{state.run_id} finalize_run: auto-pr created #{pr_url}")
        record_pr_association(state.run_id, pr_url)
        signal_pr_ready(state, pr_url)
        record_review_findings(state, pr_url, head)

      {:error, reason} ->
        # The run produced commits but no PR. Logging at warning previously
        # let this pass as a clean completion; surface it at error level so
        # the failure is attributable to the run.
        Logger.error(
          "RunExecutor #{state.run_id} finalize_run: auto-pr FAILED: #{inspect(reason)}"
        )
    end

    result
  end

  # TRD-034: the commit the review was produced for, the run branch's local tip. An
  # `{:error, reason}` when it cannot be resolved (the findings are then not recorded and the PR
  # evaluates `findings_absent`).
  defp reviewed_head(state) do
    with {:ok, base_branch} <- run_base_branch(state),
         context = auto_pr_context(state, base_branch),
         {:ok, branch} <- AutoPR.resolve_head_branch(context),
         {:ok, sha} <- resolve_revision(context.cwd, "refs/heads/" <> branch) do
      sha
    else
      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, {:head_unresolvable, Exception.message(error)}}
  end

  # Reads the completion artifact once and records the typed outcome (`run.pr.findings`) for
  # `pr_url` at `head`, independently of the ready signal. Best effort but loud: a failure
  # appends nothing, is logged at error level, and the PR evaluates `findings_absent`.
  defp record_review_findings(state, pr_url, {:error, reason}) do
    Logger.error(
      "RunExecutor #{state.run_id} finalize_run: findings of PR #{pr_url} NOT recorded, the " <>
        "local tip could not be resolved: #{inspect(reason)}"
    )

    {:error, reason}
  end

  defp record_review_findings(state, pr_url, head) when is_binary(head) do
    artifact_path = completion_artifact_path(state)
    # One read: the findings, the judgement and the digest of the artifact all come from the
    # same bytes.
    loaded = ReviewFindings.load(artifact_path)
    outcome = parse_loaded_findings(loaded)
    judgement = parse_loaded_judgement(loaded)
    recorded_at = System.system_time(:millisecond)

    payload =
      %{
        run_id: state.run_id,
        project_id: project_id(state),
        task_id: task_id(state),
        pr_url: pr_url,
        head_sha: head,
        artifact_path: artifact_path,
        artifact_sha256: artifact_sha256(loaded, artifact_path),
        judgement: judgement,
        recorded_at: recorded_at
      }
      |> Map.merge(findings_payload(outcome))

    case dispatch_system_command(
           "run.pr.findings",
           Identity.run_pr_findings_command_id(state.run_id, nil, head, recorded_at),
           "run:#{state.run_id}",
           payload
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "RunExecutor #{state.run_id} finalize_run: findings of PR #{pr_url} NOT recorded: " <>
            "#{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp findings_payload({:recorded, %ReviewFindings.Record{findings: findings}}) do
    %{
      status: "recorded",
      findings: Enum.map(findings, &Map.from_struct/1),
      defect: nil,
      defect_detail: nil
    }
  end

  defp findings_payload(:absent),
    do: %{status: "absent", findings: [], defect: nil, defect_detail: nil}

  defp findings_payload(outcome) do
    {defect, detail} = ReviewFindings.defect(outcome)

    %{
      status: "malformed",
      findings: [],
      defect: Atom.to_string(defect),
      defect_detail: detail
    }
  end

  defp parse_loaded_findings({:ok, contents}), do: ReviewFindings.parse(contents)
  defp parse_loaded_findings(other), do: other

  # TRD-041: an artifact that was not read has no judgement block either.
  defp parse_loaded_judgement({:ok, contents}), do: PrRisk.parse_judgement(contents)
  defp parse_loaded_judgement(_not_loaded), do: PrRisk.absent()

  # The sha of the bytes the findings and the judgement were parsed from. An artifact that could
  # not be loaded within the bound (too large) is still hashed, so the operator can name it.
  defp artifact_sha256({:ok, contents}, _path) when is_binary(contents),
    do: :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)

  defp artifact_sha256(_loaded, path) when is_binary(path) do
    case File.read(path) do
      {:ok, bytes} -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      {:error, _} -> nil
    end
  end

  defp artifact_sha256(_loaded, _path), do: nil

  # AutoPR's `{:ok, pr_url}` used to be logged and dropped here, so a PR could
  # exist on GitHub while every read model denied it:
  # run-776527010ea5d3568b742adbd25ab872 opened
  # https://github.com/ldangelo/foreman/pull/420, yet its run stream held
  # exactly RunStarted then RunCompleted and `GET /api/runs/<id>` reported no
  # PR at all. Appending `PrAssociated` is the only thing that puts the URL on
  # the run projection (see `ProjectionStore`'s "PrAssociated" clause).
  #
  # A store failure cannot be repaired from here and must not fail the run: the
  # PR is already open and the work did succeed. The event log is the only
  # durable channel for the URL, so when appending fails the URL survives in
  # this log line alone — hence `error`, with the URL spelled out so an
  # operator can re-associate it by hand.
  defp record_pr_association(run_id, pr_url) do
    case PrAssociate.store(run_id, pr_url) do
      {:ok, ^run_id} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "RunExecutor #{run_id} finalize_run: PR #{pr_url} created but NOT recorded " <>
            "on the run read model: #{inspect(reason)}"
        )
    end
  end

  # run.pr.ready is what puts a finished run's PR into the merge gate
  # (`merge_gate: :pending`). The aggregate handler, the `PrReady` event and the
  # MergeGate approval machinery all existed, but nothing dispatched the command,
  # so `merge_gate` stayed nil and `run.pr.merge` was refused for every run.
  #
  # Like `record_pr_association/2`, a failure here must not fail the run: the PR
  # is already open and the work succeeded. The deterministic command id makes a
  # repeated dispatch a no-op rather than a second `PrReady`.
  defp signal_pr_ready(state, pr_url) do
    with {:ok, base_branch} <- run_base_branch(state),
         {:ok, head_branch} <- AutoPR.resolve_head_branch(auto_pr_context(state, base_branch)),
         :ok <-
           PrReadySignal.signal(%{
             run_id: state.run_id,
             project_id: project_id(state),
             task_id: task_id(state),
             pr_url: pr_url,
             branch_name: head_branch,
             base_branch: base_branch
           }) do
      :ok
    else
      {:error, reason} ->
        Logger.error(
          "RunExecutor #{state.run_id} finalize_run: PR #{pr_url} created but run.pr.ready " <>
            "was NOT signalled, so the merge gate never engages: #{inspect(reason)}"
        )
    end
  end

  defp maybe_auto_pr(state) do
    if phase_pr_created_or_reused?(state.run_id) do
      # The phase PR IS the run's one PR. Returning it (instead of `:noop`) lets
      # `finalize_run/1` associate it with the run and signal `run.pr.ready`;
      # before, a `stack_pr` run never reached the merge gate or the PR watcher
      # and its thread sat in Idle/no_pr beside an open PR.
      case phase_pr_url(state.run_id) do
        url when is_binary(url) ->
          Logger.info(
            "RunExecutor #{state.run_id} finalize_run: skipping final auto-pr; phase PR #{url} is the run's PR"
          )

          {:ok, url}

        nil ->
          Logger.info(
            "RunExecutor #{state.run_id} finalize_run: skipping final auto-pr because phase PR records exist"
          )

          :noop
      end
    else
      auto_pr(state)
    end
  end

  defp maybe_record_phase_pr(state, phase_spec, phase_index, worktree_record, artifact_path) do
    if Map.get(phase_spec, :stack_pr) == true do
      request_phase_pr(state, phase_spec, phase_index, worktree_record, artifact_path)
    else
      :ok
    end
  end

  defp request_phase_pr(state, phase_spec, phase_index, %{worktree_path: cwd}, artifact_path)
       when is_binary(cwd) and cwd != "" do
    phase_id = Identity.phase_id(state.run_id, phase_index)

    if phase_pr_recorded_for_phase?(state.run_id, phase_id) do
      :ok
    else
      with {:ok, base_branch} <- run_base_branch(state),
           {:ok, head_branch} <- run_head_branch(state),
           {:ok, record} <-
             PhasePR.maybe_create(%PhasePR.Request{
               run_id: state.run_id,
               phase_id: phase_id,
               phase_index: phase_index,
               phase_name: phase_spec_name(phase_spec),
               base_branch: base_branch,
               base_ref: run_base_commit(state),
               head_branch: head_branch,
               cwd: cwd,
               artifact_path: artifact_path,
               task_title: phase_pr_task_title(state),
               existing_records: phase_pr_records(state.run_id)
             }) do
        record_phase_pr(record)
      else
        {:error, %PhasePR.Error{} = error} ->
          {:error, {:phase_pr_failed, error.reason, error.details}}

        {:error, reason} ->
          {:error, {:phase_pr_failed, reason}}
      end
    end
  end

  defp request_phase_pr(_state, _phase_spec, phase_index, worktree_record, _artifact_path) do
    {:error, {:phase_pr_worktree_unresolved, phase_index, worktree_record}}
  end

  defp run_head_branch(state) do
    case get_in(state, [:last_worktree, :branch]) do
      branch when is_binary(branch) and branch != "" -> {:ok, branch}
      _ -> {:error, :phase_pr_head_branch_unresolved}
    end
  end

  # The phase PR's title source, read through the same plumbing the final AutoPR uses
  # (`task_backed?/1` + `task_field/2`): no new channel. A run with no task, or a task with no
  # title, leaves the field nil and `PhasePR` falls back itself.
  defp phase_pr_task_title(state) do
    if task_backed?(state) do
      task_field(Map.get(state, :task) || %{}, :title)
    end
  end

  defp record_phase_pr(%PhasePR.Record{} = record) do
    payload = Map.from_struct(record)

    case dispatch_system(
           "phase_pr.record",
           payload,
           record.run_id,
           record.phase_id,
           "phase_pr:#{record.run_id}:#{record.phase_id}"
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:phase_pr_record_failed, reason}}
    end
  end

  defp phase_pr_created_or_reused?(run_id) do
    run_id
    |> phase_pr_records()
    |> Enum.any?(&(Map.get(&1, :status) in ["created", "existing", :created, :existing]))
  end

  # The URL of the latest created-or-reused phase PR (highest phase index).
  defp phase_pr_url(run_id) do
    run_id
    |> phase_pr_records()
    |> Enum.filter(fn record ->
      Map.get(record, :status) in ["created", "existing", :created, :existing] and
        is_binary(Map.get(record, :pr_url)) and Map.get(record, :pr_url) != ""
    end)
    |> Enum.max_by(&(Map.get(&1, :phase_index) || 0), fn -> nil end)
    |> case do
      nil -> nil
      record -> record.pr_url
    end
  end

  defp phase_pr_recorded_for_phase?(run_id, phase_id) do
    run_id
    |> phase_pr_records()
    |> Enum.any?(fn record ->
      Map.get(record, :phase_id) == phase_id and
        Map.get(record, :status) in ["created", "existing", :created, :existing]
    end)
  end

  defp phase_pr_records(run_id) do
    case ProjectionStore.run(run_id) do
      %{phase_prs: phase_prs} when is_list(phase_prs) -> phase_prs
      _ -> []
    end
  end

  # Auto-PR for a finished run. The base branch is resolved BEFORE anything is
  # pushed: with no base there is no defensible PR to open.
  #
  # `gh` must run from the repo root so it resolves the correct remote — which
  # is also the checkout `run_base_branch/1` took the base branch name from.
  defp auto_pr(state) do
    case run_base_branch(state) do
      {:ok, base_branch} ->
        state
        |> auto_pr_context(base_branch)
        |> AutoPR.maybe_create_pr()

      {:error, reason} ->
        {:error, {:auto_pr_base_branch_unresolved, reason}}
    end
  end

  defp auto_pr_context(state, base_branch) do
    %{
      run_id: state.run_id,
      base_branch: base_branch,
      artifact_path: completion_artifact_path(state),
      # The repository root the artifact path is made relative to in the PR body:
      # the artifact sits in the run worktree, while `cwd` is the project root.
      artifact_root: get_in(state, [:last_worktree, :worktree_path]),
      head_branch: get_in(state, [:last_worktree, :branch]),
      cwd: vcs_working_directory(state)
    }
    |> maybe_put_auto_pr_task_metadata(state)
    |> maybe_put_base_ref(run_base_commit(state))
    |> PrBodyContext.put_headings(Map.get(state, :project_settings))
  end

  defp maybe_put_auto_pr_task_metadata(context, state) do
    task = Map.get(state, :task) || %{}

    if task_backed?(state) do
      context
      |> maybe_put_task_field(:task_title, task_field(task, :title))
      |> maybe_put_task_field(:task_description, task_field(task, :description))
    else
      context
    end
  end

  # A nil task field means the field was never set (the Task aggregate defaults
  # `description` to nil). Omit the key instead of storing nil, so AutoPR's
  # "absent" (`:missing` / legacy fallback) and "malformed" (`:invalid`) cases
  # stay distinguishable — an explicit `nil` must never be reachable as a
  # context value. AGENTS.md §5.3.
  defp maybe_put_task_field(context, _key, nil), do: context
  defp maybe_put_task_field(context, key, value), do: Map.put(context, key, value)

  # The commit the run was cut from: the base a PR must be cut on top of. It is the
  # commit the worktree was created with, so it is the same base whether the base is
  # named by branch or resolved to a sha.
  defp maybe_put_base_ref(context, nil), do: context
  defp maybe_put_base_ref(context, base_ref), do: Map.put(context, :base_ref, base_ref)

  defp task_backed?(state) do
    task = Map.get(state, :task) || %{}
    Map.get(state, :source) == :task or present?(task_field(task, :task_id))
  end

  defp task_field(task, key) when is_map(task) do
    case {Map.fetch(task, key), Map.fetch(task, to_string(key))} do
      {{:ok, value}, _} -> value
      {:error, {:ok, value}} -> value
      {:error, :error} -> nil
    end
  end

  defp task_field(_task, _key), do: nil

  defp present?(value), do: is_binary(value) and value != ""

  # The branch a PR must target, or the typed reason Foreman cannot name it.
  #
  # This used to read `plan_context["base_branch"]` and fall back to `"main"`.
  # Nothing writes that key: `PlanContext.build/1` does not produce it, and the
  # `base_branch` argument `work.submit` accepts is captured at the protocol
  # level only (`Mcp.Tools`) and projected into nothing the executor reads. So
  # every run targeted `main`. run-776527010ea5d3568b742adbd25ab872 was cut from
  # `feat/mcp-run-details` and opened PR #420 against `main`, whose diff was an
  # entire unrelated session of commits instead of the two documents the run
  # produced. The default is what made that wrong answer look plausible
  # (AGENTS.md 5.2), so there is no longer one.
  #
  # `:run_base_branch_unrecorded` is the ABSENT case — no phase ever started, so
  # nothing read the checkout — kept distinct from the malformed case
  # `checkout_branch/1` reports (AGENTS.md 5.3).
  defp run_base_branch(state) do
    case Map.get(state, :run_base_branch) do
      {:ok, branch} -> {:ok, branch}
      {:error, _reason} = err -> err
      nil -> {:error, {:run_base_branch_unrecorded, state.run_id}}
    end
  end

  # The commit the run's worktree was cut from: `state.run_worktree.base_ref` is
  # latched when the worktree is created and never moves, so every phase compares
  # against the same base the first phase was cut on.
  defp run_base_commit(state) do
    get_in(state, [:run_worktree, :base_ref])
  end

  defp build_request(state, phase_spec, index, worktree_record, context_bundle) do
    context = base_context(state, phase_spec, index, worktree_record)

    %{
      context: context,
      prompt: read_phase_prompt(state, phase_spec, index, context, context_bundle)
    }
  end

  # A follow-up run (`Workflow.FollowUp`) carries its already-redacted prompt in the task map; it is
  # used as it stands, never run through the template renderer (its PR text is untrusted data).
  defp read_phase_prompt(state, phase_spec, index, context, context_bundle) do
    case followup_prompt(state) do
      prompt when is_binary(prompt) -> prompt
      nil -> read_catalog_phase_prompt(state, phase_spec, index, context, context_bundle)
    end
  end

  defp followup_prompt(%{task: task}) when is_map(task) do
    case Map.get(task, :followup) do
      %{prompt: prompt} when is_binary(prompt) and prompt != "" -> prompt
      _ -> nil
    end
  end

  defp followup_prompt(_state), do: nil

  defp read_catalog_phase_prompt(state, phase_spec, index, context, context_bundle) do
    content =
      case Map.get(phase_spec, :prompt_path) do
        nil ->
          "Run phase #{phase_spec_name(phase_spec)}"

        "" ->
          "Run phase #{phase_spec_name(phase_spec)}"

        path when is_binary(path) ->
          case Catalog.read_prompt(path) do
            {:ok, content} ->
              content

            {:error, :prompt_not_tracked} ->
              raise "RunExecutor: prompt file #{path} is not tracked by the workflow catalog"
          end
      end

    render_prompt_template(content, state, phase_spec, index, context, context_bundle)
  end

  defp render_prompt_template(content, state, phase_spec, index, context, context_bundle) do
    assigns = prompt_template_assigns(state, phase_spec, index, context, context_bundle)

    result =
      content
      |> render_sections(assigns)

    Regex.replace(~r/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/, result, fn _match, key ->
      Map.get(assigns, key, "{{#{key}}}")
    end)
  end

  # Renders {{var}} placeholders inside a phase.command string with
  # shell-safe single-quote-escaped values. Variables come from the same
  # assigns map used by render_prompt_template/4 so manifests can reference
  # {{input.prompt}}, {{project_id}}, etc. in their command string.
  # Manifests that don't reference any variable still work (no-op).

  defp maybe_put_command_phase_inbox_system_prompt(driver_opts, state, phase_spec) do
    if command_phase_inbox_progress_covered?(state, phase_spec) do
      append_system_prompt(driver_opts, command_phase_inbox_progress_system_prompt())
    else
      driver_opts
    end
  end

  defp log_project_context(state, %{system_text: text} = bundle) when is_binary(text) do
    Logger.info(
      "project context built run_id=#{state.run_id} sha256=#{bundle.sha256} " <>
        "bytes=#{bundle.bytes} truncated=#{length(bundle.truncated)}"
    )
  end

  defp log_project_context(_state, _bundle), do: :ok

  # Records what the launch's bundle delivered, through the `phase.context` command
  # on the Phase aggregate (never an append from here). A launch with no context
  # (no project, no sections: `system_text` nil) records nothing.
  #
  # A delivery the phase entry already records (same `sha256`) is not dispatched
  # again: one record per delivery, decided by the entry's state. A delivery that
  # differs, or follows a resumed retry that cleared the entry, is recorded under an
  # id that cannot collide with an earlier delivery of the same hash (see
  # `dispatch_project_context/4`). A rejected or failed dispatch is returned, never
  # dropped (AGENTS.md 5.2).
  defp record_project_context(state, phase_index, %{system_text: text} = bundle)
       when is_binary(text) and text != "" do
    phase_id = Identity.phase_id(state.run_id, phase_index)

    payload = %{
      run_id: state.run_id,
      phase_id: phase_id,
      sections: Enum.map(bundle.sections, &%{id: to_string(&1.id), bytes: byte_size(&1.body)}),
      sha256: bundle.sha256,
      bytes: bundle.bytes,
      truncated:
        Enum.map(bundle.truncated, fn cut ->
          %{cut | section: to_string(cut.section)}
        end),
      redactions: bundle.redactions,
      redaction_scope: "project_context_sections"
    }

    case current_context_sha256(state.run_id, phase_id) do
      sha when sha == bundle.sha256 ->
        :ok

      _differs_or_absent ->
        dispatch_project_context(state, phase_id, payload, bundle.sha256)
    end
  end

  defp record_project_context(_state, _phase_index, _bundle), do: :ok

  defp current_context_sha256(run_id, phase_id) do
    case phase_entry(run_id, phase_id) do
      %{context: %{sha256: sha}} -> sha
      _ -> nil
    end
  end

  defp phase_entry(run_id, phase_id),
    do: run_id |> ProjectionStore.phases_for_run() |> Enum.find(&(&1.phase_id == phase_id))

  # The id carries how many context records the phase has taken (0 before the
  # first), which grows with every record and survives the resumed retry that clears
  # the entry's `context`. So two deliveries of the same hash that are not adjacent
  # (A, B, A) never share an id, while the SAME command replayed (a crash between the
  # append and its acknowledgement) still does and appends once. Adjacent identical
  # deliveries never reach here: the entry already says what the record would.
  defp dispatch_project_context(state, phase_id, payload, sha256) do
    prior = (phase_entry(state.run_id, phase_id) || %{}) |> Map.get(:context_records, 0)

    case dispatch_system(
           "phase.context",
           payload,
           state.run_id,
           "#{phase_id}:#{Incarnation.id()}:#{prior}:#{sha256}",
           "phase:#{state.run_id}:#{phase_id}"
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:project_context_record_failed, reason}}
    end
  end

  # The evidence AC-005-2 / AC-006-1 ask for, log-only (TRD OTD-2): the model THIS
  # phase's driver is handed, the rule that chose it, and the workflow manifest
  # the phase came from. Emitted where `build_agent_launch/8` hands the value to
  # the driver, so the line cannot describe a different model than the launch
  # uses. The workflow name and manifest path are read from the frozen
  # `workflow_snapshot` (`Approval.resolve_workflow_snapshot/2`), the same record
  # `RunStarted` persists on the run.
  defp log_phase_model(state, phase_spec, phase_index, provider, %ModelResolution{} = resolution) do
    snapshot = state_task_workflow_snapshot(state)
    workflow = snapshot_text(snapshot, :workflow_name)
    manifest_path = snapshot_text(snapshot, :manifest_path)
    phase = phase_spec_name(phase_spec)

    Logger.info(
      "RunExecutor #{state.run_id} phase #{inspect(phase)} model resolution: " <>
        "provider=#{provider} model=#{inspect(resolution.model)} source=#{resolution.source} " <>
        "workflow=#{inspect(workflow)} manifest=#{inspect(manifest_path)}",
      run_id: state.run_id,
      task_id: task_id(state),
      phase_index: phase_index,
      operation: "run_executor.phase_model"
    )
  end

  # The snapshot is atom-keyed while the approving process still holds it and
  # string-keyed once the projection is rebuilt from the event log (see
  # `extract_phase_specs/1`); this one reader takes either. Blank is absent.
  defp snapshot_text(snapshot, key) when is_atom(key) do
    case Map.get(snapshot, key) || Map.get(snapshot, Atom.to_string(key)) do
      value when is_binary(value) and value != "" -> value
      _absent -> nil
    end
  end

  # Context first, then any later source, separated by a blank line.
  defp append_system_prompt(driver_opts, text) when text in [nil, ""], do: driver_opts

  defp append_system_prompt(driver_opts, text) do
    case Keyword.get(driver_opts, :system_prompt) do
      existing when is_binary(existing) and existing != "" ->
        Keyword.put(driver_opts, :system_prompt, existing <> "\n\n" <> text)

      _ ->
        Keyword.put(driver_opts, :system_prompt, text)
    end
  end

  defp project_context_bundle(state, failure_level) do
    case project_id(state) do
      id when is_binary(id) and id != "" ->
        case ProjectContext.build(id) do
          {:ok, bundle} ->
            bundle

          {:error, reason} ->
            Logger.log(
              failure_level,
              "project context unavailable run_id=#{state.run_id} reason=#{inspect(reason)}"
            )

            nil
        end

      _ ->
        nil
    end
  end

  defp project_context_section_body(nil, _id), do: ""

  defp project_context_section_body(bundle, id) do
    case Enum.find(bundle.sections, &(&1.id == id)) do
      nil -> ""
      section -> section.body
    end
  end

  defp command_phase_inbox_progress_covered?(state, phase_spec) do
    # Outer state.task is atom-keyed per ProjectionStore/TaskApproved
    # deserialization (see comment on load_phases_for_run/1, lines 261-266).
    # Inner workflow_snapshot is string-keyed because the snapshot's contents
    # round-trip through JSON when the resolved phase is frozen onto a domain
    # event. Read each at the boundary with the convention it actually has;
    # do NOT pattern-match both forms (AGENTS.md §5.4).
    workflow_snapshot = state_task_workflow_snapshot(state)

    workflow_name =
      workflow_snapshot_string(workflow_snapshot, "workflow_name") ||
        Map.get(state.task, :workflow_name) ||
        Map.get(state.task, :workflow_type)

    phase_name = phase_spec_name(phase_spec)

    phase_action(phase_spec) == :command and
      is_binary(workflow_name) and workflow_name != "" and
      MapSet.member?(
        Map.get(@command_phase_inbox_progress_targets, workflow_name, MapSet.new()),
        phase_name
      )
  end

  # Reads state.task[:workflow_snapshot]. Atom-keyed per AGENTS.md §5.4 — any
  # string-key variant here would be a producer-side bug, not a defensive
  # read. Returns an empty map when no snapshot is attached.
  defp state_task_workflow_snapshot(state) do
    case Map.fetch(state.task, :workflow_snapshot) do
      {:ok, snapshot} when is_map(snapshot) -> snapshot
      _ -> %{}
    end
  end

  # Reads a key from the inner workflow_snapshot (string-keyed by JSON
  # round-trip, see above). Empty/missing values fall through to `next`,
  # so callers can chain `a || b || c` lookups against the same snapshot.
  defp workflow_snapshot_string(snapshot, key) when is_binary(key) do
    case Map.fetch(snapshot, key) do
      {:ok, ""} -> nil
      {:ok, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp command_phase_inbox_progress_system_prompt do
    String.trim(@command_phase_inbox_progress_system_prompt)
  end

  defp render_command_template(nil, _state, _phase_spec, _index, _context_bundle), do: nil

  defp render_command_template(command, state, phase_spec, index, context_bundle)
       when is_binary(command) do
    assigns = prompt_template_assigns(state, phase_spec, index, %{}, context_bundle)

    Regex.replace(~r/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/, command, fn _match, key ->
      case Map.get(assigns, key) do
        nil -> "''"
        value -> shell_quote(value)
      end
    end)
  end

  # Shell-safe single-quote wrapping: every embedded ' becomes '\''
  # (close-quote, escaped-quote, open-quote), the standard POSIX idiom.
  # The result is safe to interpolate into a shell command line under
  # any input, including values containing $, `, ;, &, |, etc.
  defp shell_quote(value) when is_binary(value) do
    escaped = String.replace(value, "'", "'\\''")
    "'" <> escaped <> "'"
  end

  defp shell_quote(value), do: shell_quote(to_string(value))

  # Strips {{#section KEY}}...{{/section}} blocks when KEY is empty.
  defp render_sections(content, assigns) do
    pattern = ~r"{{#section\s+([A-Za-z0-9_.-]+)}}(.*?){{/section}}"s

    Regex.replace(pattern, content, fn _match, key, inner ->
      case Map.get(assigns, key, "") do
        "" -> ""
        _ -> inner
      end
    end)
  end

  def prompt_template_assigns(state, phase_spec, index, context, context_bundle) do
    phase_index = prompt_phase_index(phase_spec, index)
    artifact_path = __MODULE__.ArtifactTemplate.path(state, phase_spec, phase_index)

    workflow_snapshot =
      Map.get(state.task, :workflow_snapshot) || Map.get(state.task, "workflow_snapshot") || %{}

    base =
      context
      |> Enum.map(fn {key, value} -> {to_string(key), render_template_value(value)} end)
      |> Map.new()

    repositories = prompt_repositories(state)

    Map.merge(base, %{
      "project_context" => (context_bundle && context_bundle.system_text) || "",
      "project_instructions" => project_context_section_body(context_bundle, :instructions),
      "project_memory" => project_context_section_body(context_bundle, :memory),
      "artifact_path" => artifact_path,
      "phase_index" => Integer.to_string(phase_index),
      "phase_name" => phase_spec_name(phase_spec),
      "project_id" => project_id(state),
      "run_id" => state.run_id,
      "task_id" => task_id(state),
      "workflow_digest" =>
        render_template_value(
          Map.get(workflow_snapshot, :workflow_digest) ||
            Map.get(workflow_snapshot, "workflow_digest") ||
            Map.get(state.task, :workflow_digest) || Map.get(state.task, "workflow_digest")
        ),
      "workflow_name" =>
        render_template_value(
          Map.get(workflow_snapshot, :workflow_name) ||
            Map.get(workflow_snapshot, "workflow_name") ||
            Map.get(state.task, :workflow_name) || Map.get(state.task, "workflow_name") ||
            Map.get(state.task, :workflow_type) || Map.get(state.task, "workflow_type")
        ),
      "input.prompt" => input_prompt(workflow_snapshot),
      "input.prompt_argument" => input_prompt_argument(workflow_snapshot),
      "task.title" => render_template_value(task_field(Map.get(state, :task) || %{}, :title)),
      "task.description" =>
        render_template_value(task_field(Map.get(state, :task) || %{}, :description)),
      "repositories" => render_template_value(repositories),
      "repositories_count" => Integer.to_string(length(repositories))
    })
  end

  # The run's repositories for prompt templates: string-keyed
  # `%{"id", "path", "branch", "primary"}` (`path` is the run's WORKTREE for
  # that repository), primary first. Empty for a run without a worktree.
  defp prompt_repositories(state) do
    case Map.get(state, :run_worktree) do
      nil ->
        []

      primary_record ->
        for entry <- repo_entries(state, primary_record) do
          %{
            "id" => entry.id,
            "path" => entry.path,
            "branch" => entry.branch,
            "primary" => entry.primary
          }
        end
    end
  end

  defp input_prompt(workflow_snapshot) do
    with {:ok, input} <- Map.fetch(workflow_snapshot, "input"),
         {:ok, prompt} <- Map.fetch(input, "prompt"),
         true <- is_binary(prompt) do
      prompt
    else
      _ -> ""
    end
  end

  defp input_prompt_argument(workflow_snapshot) do
    with {:ok, input} <- Map.fetch(workflow_snapshot, "input"),
         {:ok, prompt} <- Map.fetch(input, "prompt"),
         true <- is_binary(prompt) do
      Jason.encode!(prompt)
    else
      _ -> ""
    end
  end

  defp prompt_phase_index(phase_spec, index) when is_integer(index) and index >= 1 do
    case phase_value(phase_spec, :index) do
      value when is_integer(value) and value >= 1 -> value
      _ -> index
    end
  end

  defp prompt_phase_index(phase_spec, index), do: phase_number(phase_spec, index)

  defp render_template_value(nil), do: ""
  defp render_template_value(value) when is_binary(value), do: value
  defp render_template_value(value) when is_integer(value), do: Integer.to_string(value)
  defp render_template_value(value) when is_float(value), do: Float.to_string(value)
  defp render_template_value(value) when is_boolean(value), do: to_string(value)

  defp render_template_value(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> encoded
      {:error, _} -> inspect(value)
    end
  end

  defp dispatch_system(type, payload, run_id, suffix, aggregate_id) do
    dispatch_system_command(
      type,
      "workflow:executor:#{type}:#{run_id}:#{suffix}",
      aggregate_id,
      payload
    )
  end

  defp dispatch_system_command(type, command_id, aggregate_id, payload) do
    case CommandGateway.dispatch_system(%{
           type: type,
           command_id: command_id,
           aggregate_id: aggregate_id,
           payload: payload
         }) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        Logger.error("RunExecutor dispatch #{type} (#{command_id}) failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp base_context(state, phase_spec, index, worktree_record) do
    base = %{
      "phase_id" => Identity.phase_id(state.run_id, index),
      "run_id" => state.run_id,
      "task_id" => task_id(state),
      "working_directory" => working_directory_for(state, worktree_record)
    }

    base
    |> Map.merge(state.plan_context || %{})
    |> Map.merge(Map.get(phase_spec, :context) || %{})
    |> map_from_models(phase_spec, state)
    |> map_from_provider(phase_spec)
    |> override_working_directory(worktree_record)
  end

  # Per TRD Decision 9: when a worktree is active, its path is the
  # authoritative cwd; phase-level context must NOT override it. The
  # overlay merge above preserves all other phase context (script_key,
  # etc.); this final step only pins the worktree's path on top.
  defp override_working_directory(context, nil), do: context

  defp override_working_directory(context, %{worktree_path: path})
       when is_binary(path) and path != "" do
    Map.put(context, "working_directory", path)
  end

  # Inject workflow-declared model into context (Req-020).
  # phase_spec.models is %{"default" => "MiniMax"} from YAML,
  # normalized to atom-keyed map by PhaseSpec.normalize/1.
  defp map_from_models(context, spec, state) do
    case phase_model(spec, state) do
      nil -> context
      model -> Map.put(context, :model, model)
    end
  end

  # Injects the declared `PhaseSpec.provider` into context AFTER the raw
  # `context:` merge earlier in this pipe, so an explicit `provider:` field
  # always wins over anything a phase's free-form `context:` block happens to
  # also set. `JidoHarness.request_provider/1` reads this same `context.provider`
  # key either way — this does not change that contract, it adds the
  # documented, validated path to it.
  defp map_from_provider(context, spec) do
    case Map.get(spec, :provider) do
      value when is_binary(value) and value != "" -> Map.put(context, :provider, value)
      _ -> context
    end
  end

  # Shared by `dispatch_agent/5` (the actual model passed to the driver) and
  # `preflight_providers_and_models/1` (the live catalog check before phase 1
  # dispatches) — one extraction, not two hand-written copies of the same
  # `models.default` lookup.
  #
  # Precedence: the phase's `models.default` > the project's `thread_model` >
  # provider default (no model), decided once in `ModelResolution.resolve/2`.
  # The project value comes from the settings latched in executor state
  # (`latch_project_settings/1`). `resolve_phase_model/2` also names the rule
  # that won (`:source`), which the launch log and every `PreflightFailure`
  # record next to the model; `phase_model/2` is just its value.
  defp phase_model(phase_spec, state), do: resolve_phase_model(phase_spec, state).model

  defp resolve_phase_model(phase_spec, state) do
    ModelResolution.resolve(
      phase_declared_model(phase_spec),
      project_setting(state, :thread_model)
    )
  end

  defp phase_declared_model(phase_spec) do
    case Map.get(phase_spec, :models) do
      nil ->
        nil

      %{"default" => m} when is_binary(m) ->
        m

      %{default: m} when is_binary(m) ->
        m

      %{} = models ->
        v = Map.get(models, :default) || Map.get(models, "default")
        if is_binary(v), do: v, else: nil

      _ ->
        nil
    end
  end

  # The phase's working directory: the worktree when the phase provisioned
  # one, otherwise the project root the frozen plan context resolved. Plan
  # runs already advertise that root to the agent in the phase context JSON
  # (`base_context/4` merges `plan_context` over the base), so the cwd the
  # agent is launched in — and every path resolved against it — must agree
  # with it. `working_directory/1` alone answers $HOME here: no projection
  # populates `task.working_directory`.
  defp working_directory_for(state, nil) do
    case state.plan_context do
      %{"working_directory" => dir} when is_binary(dir) and dir != "" -> dir
      _ -> working_directory(state.task)
    end
  end

  defp working_directory_for(_state, %{worktree_path: path}) when is_binary(path) and path != "",
    do: path

  defp working_directory(task) do
    case Map.get(task, :working_directory) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> System.fetch_env!("HOME")
    end
  end

  # Working directory for git/gh at finalize time.
  #
  # `working_directory/1` falls back to $HOME when the task carries no
  # directory, which is the case for `work.submit` runs (they have no task).
  # $HOME is not a git repository, so AutoPR failed with
  # "fatal: not a git repository" — a plausible-looking default that is wrong
  # for every VCS operation.
  #
  # Resolution order: the frozen plan context (task-approved runs), then the
  # registered project's own path (work.submit runs, whose PlanContext.build
  # returns :not_applicable and therefore carries no project_root), then the
  # task directory.
  defp vcs_working_directory(state) do
    case state.plan_context do
      %{"project_root" => root} when is_binary(root) and root != "" ->
        root

      _ ->
        project_path(state) || working_directory(state.task)
    end
  end

  # The project's registered path, unless the run's PRIMARY repository is a
  # non-primary repository of the project (a run targeted at repository `b`),
  # in which case it is that repository's path.
  defp project_path(state) do
    primary_override_path(state) || registered_path_of_project(state)
  end

  defp registered_path_of_project(state) do
    with id when is_binary(id) and id != "" <- project_id(state),
         %{} = projection <- ProjectionStore.project_projection(id),
         path when is_binary(path) and path != "" <-
           Map.get(projection, :path) || Map.get(projection, "path") do
      path
    else
      _ -> nil
    end
  end

  defp primary_override_path(state) do
    case Map.get(state, :run_repos) do
      %{primary: %{id: id, path: path}, project_primary_id: project_primary_id}
      when id != project_primary_id and is_binary(path) ->
        path

      _ ->
        nil
    end
  end

  @doc """
  Checkout root of one repository of the run's project.

  `nil` is the run's primary repository. Any other id must be registered on
  the run's project (`ProjectionStore.project_repository/2`); an unregistered
  id is `{:error, {:unknown_repo, id}}`, so a caller can never reach a path
  that is not one of the project's repositories.
  """
  @spec repo_root(map(), String.t() | nil) ::
          {:ok, String.t()} | {:error, {:unknown_repo, term()} | :project_path_missing}
  def repo_root(state, nil) do
    case project_path(state) do
      nil -> {:error, :project_path_missing}
      path -> {:ok, path}
    end
  end

  def repo_root(state, repo_id) when is_binary(repo_id) do
    with id when is_binary(id) and id != "" <- project_id(state),
         %{path: path} when is_binary(path) and path != "" <-
           ProjectionStore.project_repository(id, repo_id) do
      {:ok, path}
    else
      _ -> {:error, {:unknown_repo, repo_id}}
    end
  end

  def repo_root(_state, repo_id), do: {:error, {:unknown_repo, repo_id}}

  # Resolves the run's repository set from the task (or, for a work run with
  # no task fields, the run projection) and applies the run-start gate. A run
  # that names no repository is the single-repository run: nothing is read,
  # `state` is returned untouched.
  defp resolve_run_repo_set(state) do
    with id when is_binary(id) and id != "" <- project_id(state),
         request = run_repo_request(state),
         {:ok, resolved} <-
           RunRepoSet.resolve(id, request, max_repos_per_run(state)),
         :ok <- RunRepoSet.gate(resolved),
         :ok <- reject_stacked_prs_across_repos(state, resolved) do
      case resolved do
        :single -> {:ok, state}
        %{} -> {:ok, Map.put(state, :run_repos, resolved)}
      end
    else
      {:error, _reason} = error -> error
      _no_project -> {:ok, state}
    end
  end

  # Stacked per-phase PRs (`stack_pr: true`) are primary-only (`PhasePR`); a run
  # over several repositories cannot honour them, and workflow validation cannot
  # know the repository count, so the run is refused here, at its start.
  defp reject_stacked_prs_across_repos(state, %{extras: [_ | _]}) do
    if Enum.any?(Map.get(state, :phase_specs) || [], &(Map.get(&1, :stack_pr) == true)),
      do: {:error, :stack_pr_unsupported_multi_repo},
      else: :ok
  end

  defp reject_stacked_prs_across_repos(_state, _resolved), do: :ok

  defp run_repo_request(state) do
    from_task = repo_request(state.task)

    if from_task == %{} do
      case ProjectionStore.run(state.run_id) do
        %{} = run -> repo_request(run)
        _ -> %{}
      end
    else
      from_task
    end
  end

  defp repo_request(source) do
    Enum.reduce([:repo_id, :repo_ids], %{}, fn key, acc ->
      case Map.get(source, key) || Map.get(source, Atom.to_string(key)) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp max_repos_per_run(state) do
    case Map.get(state, :project_settings) do
      %ForemanServer.ProjectSettings{max_repos_per_run: max} when is_integer(max) -> max
      _ -> ForemanServer.Aggregates.Project.Settings.default_max_repos_per_run()
    end
  end

  # ---------------------------------------------------------------------------
  # Worktree provisioning — ONE worktree per RUN, declared per WORKFLOW
  # ---------------------------------------------------------------------------
  #
  # A run gets exactly one worktree, provisioned by its first phase and reused
  # unchanged by every phase after it. The whole workflow executes in that
  # single checkout on a single branch, so a later phase sees its predecessors'
  # files directly rather than inheriting them through a chain of per-phase
  # branches.
  #
  # The declaration is therefore WORKFLOW-level: `state.worktree_spec` comes
  # from the manifest's top-level `worktree:` key (see `WorktreeSpec`), not from
  # a phase. `enabled: false` opts the whole workflow out and provisions
  # nothing.
  #
  # This replaced a per-phase design on both axes. Each phase used to create its
  # own worktree directory and branch, cut from the previous phase's branch tip,
  # destroyed at the phase boundary — a strictly worse way to express "the
  # artifacts flow forward", needing the predecessor's branch to outlive its
  # worktree, leaving N branches per run for AutoPR to pick the last of, and
  # tearing down state at every boundary that never needed tearing down. And
  # each phase used to carry its own `worktree:` block, which for a run-scoped
  # resource meant N declarations could contradict each other while only the
  # first could be honored.
  #
  # Worse, the phase-level block selected between two non-interchangeable
  # provisioning functions: declaring it routed the run through one that
  # required an ImplementationContext, so `worktree: {enabled: true}` on a
  # plan-type workflow did not restate the default — it failed the run. There is
  # now ONE provisioning path (`create_run_worktree/2`) and the block is legal on
  # every workflow; whether the frozen `source_revision` pins the base is a
  # property of the RUN (does it carry an ImplementationContext), never of the
  # declaration.
  defp maybe_create_worktree(state, phase_index) do
    case state.worktree_spec do
      %{enabled: false} ->
        # A run continued from its source branch is cut from it in its own worktree: with none there is
        # nothing to cut, and the PR base `remember_run_base_branch/1` records would be a lie.
        case source_branch(state) do
          nil -> {:ok, nil}
          branch -> {:error, {:source_branch_needs_worktree, branch}}
        end

      _ ->
        ensure_run_worktree(state, phase_index)
    end
  end

  # Reuse before create. `state.run_worktree` is written by
  # `remember_run_worktree/2` when the run's worktree is provisioned and
  # survives every later phase in the executor's state.
  defp ensure_run_worktree(state, phase_index) do
    case Map.get(state, :run_worktree) do
      %{worktree_path: path} = record when is_binary(path) and path != "" ->
        with {:ok, reused} <- reuse_run_worktree(record, path),
             :ok <- verify_secondary_worktrees(state) do
          {:ok, reused}
        end

      nil ->
        create_run_worktree(state, phase_index)
    end
  end

  # A reused worktree carries one per-phase value: `base_ref`, refreshed to the
  # shared checkout's current HEAD. That is what keeps the discovery gate
  # honest across phases — `capture_planning_document/4` diffs
  # `<base_ref>..HEAD` for documents NEW IN THE PHASE, and `commit_phase_worktree/4`
  # commits at each phase boundary, so HEAD at phase N's start is exactly
  # "everything phases 1..N-1 produced". Phase 1's PRD is therefore correctly
  # not a candidate in phase 2.
  #
  # A phase declaring `commit: false` DOES now reach a discovery-gated phase
  # with its work still pending — the load-time guard that forbade it,
  # `Interpreter.validate_commit_deferral!/2`'s `requiredFile` clause (that
  # function is now `validate_commit_cleanup!/3`, and carries no such clause), was
  # deleted deliberately, because forbidding it also forbade the phase batching
  # the `commit:` tag exists to provide. When that happens HEAD has not moved,
  # so the predecessor's uncommitted document IS a candidate for the successor's
  # gate. That is a property of discovery's scope, not a manifest defect, and it
  # is the operator's stated intent: phases that batch into one commit are one
  # unit of work. Do not re-add a load-time veto here.
  #
  # A worktree that has vanished mid-run is a hard failure (AGENTS.md 5.2/5.3):
  # continuing would run the phase against whatever directory git resolves
  # instead, and produce a plausible-looking artifact from the wrong tree.
  defp reuse_run_worktree(record, path) do
    if File.dir?(path) do
      case resolve_revision(path, "HEAD") do
        {:ok, head} -> {:ok, %{record | base_ref: head}}
        {:error, reason} -> {:error, {:run_worktree_head_unresolvable, path, reason}}
      end
    else
      {:error, {:run_worktree_vanished, path}}
    end
  end

  # The single provisioning path. It takes no phase and no phase-level block:
  # everything declarable comes from `state.worktree_spec` (the workflow's
  # top-level `worktree:`), and everything derived comes from the run.
  #
  # `project_root` and `base_ref` are resolved by whether the RUN carries an
  # ImplementationContext, not by whether a block was declared:
  #
  #   * With one (`implement-trd*`), the root and the base are the frozen
  #     `project_root`/`source_revision` from plan context, a declared `base:`
  #     must resolve to that same revision (`assert_base_matches/3`, TRD
  #     Decisions 3/5), and `implementation_key`/`trd_scope` are carried on the
  #     record for `TRD_SCOPE`/`BEADS_DB` export.
  #   * Without one (`plan`, `prd`, `fix`, ad-hoc work), the root is the
  #     project's registered path and the base is that checkout's `HEAD`. A
  #     declared `base:` is resolved against the project root and used as-is.
  #
  # That split is why the two former functions could be merged: they differed
  # only in where those two values came from, never in what a manifest was
  # allowed to say.
  defp create_run_worktree(state, phase_index) do
    case followup_attach_branch(state) do
      nil -> create_new_run_worktree(state, phase_index)
      branch -> create_attached_run_worktree(state, phase_index, branch)
    end
  end

  # The branch a follow-up run is attached to (`Workflow.FollowUp`), or nil for every other run.
  defp followup_attach_branch(%{task: task}) when is_map(task) do
    case Map.get(task, :followup) do
      %{attach_branch: branch} when is_binary(branch) and branch != "" -> branch
      _ -> nil
    end
  end

  defp followup_attach_branch(_state), do: nil

  # A follow-up run works ON an existing branch (a PR's head) instead of cutting a new one:
  # `AttachBranch` brings the local branch to the remote tip (fast-forward only, never discarding a
  # commit) and says whether a linked worktree already holds it (reused as it stands, which keeps the
  # provider session's working directory) or one is created. A single-repository run only: a
  # repository other than the project's primary needs the multi-repo layout this does not build.
  defp create_attached_run_worktree(state, phase_index, branch) do
    spec = state.worktree_spec || %{}
    followup = Map.get(state.task, :followup, %{})

    with {:ok, project_id} <- fetch_project_id(state),
         :ok <- assert_safe_path_identifier(project_id),
         :ok <- assert_safe_path_identifier(state.run_id),
         {:ok, project_root, _base_ref, implementation_key, trd_scope} <-
           resolve_run_base(state, spec, :local_only),
         {:ok, repo_root} <- followup_repo_root(project_id, project_root, followup),
         {:ok, cleanup} <- worktree_cleanup(spec),
         default_path = run_worktree_path(project_id, state, spec),
         {:ok, plan} <-
           AttachBranch.prepare(repo_root, branch, "origin",
             default_path: default_path,
             hint_path: Map.get(followup, :worktree_path)
           ),
         phase_id = Identity.phase_id(state.run_id, phase_index),
         operation_id = Worktree.operation_id(state.run_id, nil),
         :ok <- ensure_worktree_parent_dir(plan.path),
         {:ok, _path} <-
           Worktree.create(%{
             operation_id: operation_id,
             project_id: project_id,
             run_id: state.run_id,
             phase_id: phase_id,
             repo_path: repo_root,
             worktree_path: plan.path,
             base_ref: plan.tip,
             branch: branch,
             reuse_existing: plan.mode == :reuse
           }) do
      record = %{
        operation_id: operation_id,
        worktree_path: plan.path,
        branch: branch,
        base_ref: plan.tip,
        project_root: repo_root,
        project_id: project_id,
        implementation_key: implementation_key,
        trd_scope: trd_scope,
        cleanup: cleanup
      }

      # A reused worktree was set up by the run that made it; only a fresh one runs the setup script.
      if plan.mode == :reuse, do: {:ok, record}, else: run_project_setup(state, record)
    end
  end

  defp followup_repo_root(project_id, project_root, followup) do
    case Map.get(followup, :repo_path) do
      path when path in [nil, ""] or path == project_root ->
        {:ok, project_root}

      path when is_binary(path) ->
        registered = Enum.map(ProjectionStore.project_repositories(project_id) || [], & &1.path)
        if path in registered, do: {:ok, path}, else: {:error, {:unknown_followup_repo, path}}
    end
  end

  defp create_new_run_worktree(state, phase_index) do
    spec = state.worktree_spec || %{}

    with {:ok, project_id} <- fetch_project_id(state),
         :ok <- assert_safe_path_identifier(project_id),
         :ok <- assert_safe_path_identifier(worktree_task_id(state)),
         :ok <- assert_safe_path_identifier(state.run_id),
         {:ok, project_root, base_ref, implementation_key, trd_scope} <-
           resolve_provisioned_base(state, spec),
         {:ok, cleanup} <- worktree_cleanup(spec),
         phase_id = Identity.phase_id(state.run_id, phase_index),
         operation_id = Worktree.operation_id(state.run_id, nil),
         worktree_path = run_worktree_path(project_id, state, spec),
         :ok <- assert_worktree_path_contained(project_id, state, worktree_path),
         branch = RunWorktreeLayout.branch(spec, worktree_task_id(state), state.run_id),
         :ok <- ensure_worktree_parent_dir(worktree_path) do
      Worktree.provision(%{
        operation_id: operation_id,
        project_id: project_id,
        run_id: state.run_id,
        phase_id: phase_id,
        repo_path: project_root,
        worktree_path: worktree_path,
        base_ref: base_ref,
        branch: branch
      })
      |> case do
        {:ok, %{path: ^worktree_path, reused: reused}} ->
          record = %{
            operation_id: operation_id,
            worktree_path: worktree_path,
            branch: branch,
            base_ref: base_ref,
            project_root: project_root,
            project_id: project_id,
            implementation_key: implementation_key,
            trd_scope: trd_scope,
            cleanup: cleanup
          }

          with {:ok, record} <- ready_worktree(state, record, reused) do
            create_repo_worktrees(state, phase_index, record, reused)
          end

        {:ok, %{path: other_path}} ->
          # Worktree.provision guarantees the returned path matches the requested
          # path; treat drift as a hard failure rather than passing a mismatched
          # path downstream.
          {:error, {:worktree_path_drift, worktree_path, other_path}}

        {:error, _} = err ->
          err
      end
    end
  end

  # The project's setup script (E4-S4) runs ONCE, right after the worktree is
  # first created: `ensure_run_worktree/2` returns the remembered record for
  # every later phase without coming back here, so a reused worktree never
  # re-runs it. A failing or timed-out script fails the phase before any agent
  # starts. The not-yet-remembered worktree is removed when its cleanup policy is
  # `:always`; otherwise it stays like any failed run's worktree (the projection
  # still lists it, so `RunDeleted` reclaims it).
  defp run_project_setup(state, record) do
    log_dir = Path.join([state.artifact_base || File.cwd!(), state.run_id])

    case ForemanServer.ProjectSetup.run(record.project_id, record.worktree_path, state.run_id,
           log_dir: log_dir
         ) do
      :ok ->
        {:ok, record}

      {:error, _failure} = error ->
        if record.cleanup == :always, do: do_clean_run_worktree(state, record)
        error
    end
  end

  # What a provisioned worktree needs before the run uses it. A fresh one runs
  # the project's setup script. One already on disk when the run provisions it (a
  # relaunch, with the worktree the interrupted launch left) is reused as it
  # stands - nothing reset, nothing cleaned - and was set up by the launch that
  # made it, so the script does not run again. As on a resume
  # (`rehydrate_worktree_entry/2`), an agent the dead server left running in it is
  # reaped first, or it would race the new one; one that survives is a hard
  # failure, because reusing the worktree would be unsafe.
  defp ready_worktree(state, record, false), do: run_project_setup(state, record)

  defp ready_worktree(state, record, true) do
    with :ok <- reap_orphaned_agents(state, record.worktree_path) do
      Logger.info(
        "RunExecutor #{state.run_id} found its worktree already on disk and reused it as it stands; it was neither reset nor set up again",
        run_id: state.run_id,
        task_id: task_id(state),
        operation: "run_executor.worktree_reused"
      )

      {:ok, record}
    end
  end

  # Eager provisioning of the run's secondary repositories, primary first
  # (S3 §5). Sequential: on a failure at repository N, the worktrees THIS CALL
  # created for repositories 1..N-1 (the primary included) are compensated -
  # worktree removed, branch deleted - so a failed start leaves no
  # half-provisioned run, and the phase fails with
  # `{:multi_repo_worktree_failed, repo_id, reason}`. A worktree that was
  # already on disk (`reused`) was not created here and may hold the run's
  # committed work on that branch, so it is never part of the rollback. A
  # single-repository run (no `:run_repos` extras) returns the primary record
  # untouched.
  defp create_repo_worktrees(state, phase_index, primary_record, primary_reused) do
    case Map.get(state, :run_repos) do
      %{extras: [_ | _] = extras} ->
        provision_secondaries(state, phase_index, primary_record, primary_reused, extras)

      _ ->
        {:ok, primary_record}
    end
  end

  defp provision_secondaries(state, phase_index, primary_record, primary_reused, extras) do
    created_here = if primary_reused, do: [], else: [primary_record]

    Enum.reduce_while(extras, {:ok, created_here}, fn repo, {:ok, created} ->
      case create_repo_worktree(state, phase_index, primary_record, repo) do
        {:ok, _record, true} ->
          {:cont, {:ok, created}}

        {:ok, record, false} ->
          {:cont, {:ok, [record | created]}}

        {:error, reason} ->
          _ = compensate_run_worktrees(state, phase_index, Enum.reverse(created))

          {:halt, {:error, {:multi_repo_worktree_failed, repo.id, reason}}}
      end
    end)
    |> case do
      {:ok, _created} -> {:ok, primary_record}
      {:error, _} = error -> error
    end
  end

  defp create_repo_worktree(state, phase_index, primary_record, repo) do
    task_id = worktree_task_id(state)
    project_id = primary_record.project_id
    operation_id = RunWorktreeLayout.operation_id(state.run_id, repo.id)

    worktree_path =
      RunWorktreeLayout.path(project_id, task_id, state.run_id, {:secondary, repo.id})

    with :ok <- assert_worktree_path_contained(project_id, state, worktree_path),
         :ok <- assert_git_repo(repo.path),
         {:ok, base_branch, base_ref} <- repo_base(repo),
         :ok <- ensure_worktree_parent_dir(worktree_path),
         {:ok, %{path: ^worktree_path, reused: reused}} <-
           Worktree.provision(%{
             operation_id: operation_id,
             project_id: project_id,
             run_id: state.run_id,
             phase_id: Identity.phase_id(state.run_id, phase_index),
             repo_path: repo.path,
             worktree_path: worktree_path,
             base_ref: base_ref,
             branch: primary_record.branch,
             repo_id: repo.id
           }) do
      dispatch_repo_base_branch(state.run_id, repo.id, base_branch)

      {:ok,
       %{
         operation_id: operation_id,
         worktree_path: worktree_path,
         branch: primary_record.branch,
         base_ref: base_ref,
         base_branch: base_branch,
         project_root: repo.path,
         project_id: project_id,
         implementation_key: nil,
         trd_scope: nil,
         cleanup: primary_record.cleanup,
         repo_id: repo.id
       }, reused}
    else
      {:ok, %{path: other_path}} -> {:error, {:worktree_path_drift, worktree_path, other_path}}
      {:error, _} = error -> error
    end
  end

  # A secondary repository's base: its registered `default_branch` when set
  # (base_ref = that branch's tip), else the branch checked out right now with
  # base_ref = HEAD - exactly the primary's rule. Plan-context `source_revision`
  # pinning stays primary-only.
  defp repo_base(%{path: path, default_branch: default_branch}) do
    case default_branch do
      branch when is_binary(branch) and branch != "" ->
        case resolve_revision(path, branch) do
          {:ok, sha} -> {:ok, branch, sha}
          {:error, reason} -> {:error, {:worktree_base_unresolvable, branch, reason}}
        end

      _ ->
        with {:ok, branch} <- checkout_branch(path),
             {:ok, sha} <- resolve_revision(path, "HEAD") do
          {:ok, branch, sha}
        end
    end
  end

  # Best-effort, like the primary's: persisting the base is what makes it
  # resume-safe, but a dispatch failure must not fail the run.
  defp dispatch_repo_base_branch(run_id, repo_id, branch) do
    CommandGateway.dispatch_system(%{
      type: "run.record_base_branch",
      command_id: "run_executor:base-branch:" <> run_id <> ":" <> repo_id,
      aggregate_id: "run:#{run_id}",
      payload: %{run_id: run_id, base_branch: branch, repo_id: repo_id}
    })
  end

  # Removes the given run worktrees and their branches, continuing past a
  # failure. Returns the `{repo_id, reason}` pairs that could not be removed.
  defp compensate_run_worktrees(state, phase_index, records) do
    Enum.flat_map(records, fn record ->
      repo_id = Map.get(record, :repo_id)

      case remove_run_worktree_and_branch(state, phase_index, record) do
        :ok ->
          []

        {:error, reason} ->
          Logger.warning(
            "RunExecutor #{state.run_id} rollback of #{inspect(repo_id || :primary)} worktree failed: #{inspect(reason)}",
            run_id: state.run_id,
            operation: "run_executor.worktree_rollback",
            outcome: "error"
          )

          [{repo_id, reason}]
      end
    end)
  end

  defp remove_run_worktree_and_branch(state, phase_index, record) do
    clean =
      Worktree.clean(%{
        operation_id: record.operation_id,
        project_id: record.project_id,
        run_id: state.run_id,
        phase_id: Identity.phase_id(state.run_id, phase_index),
        repo_path: record.project_root
      })

    case clean do
      result when result in [:ok, {:ok, :already_cleaned}] -> delete_run_branch(record)
      {:error, _} = error -> error
    end
  end

  defp delete_run_branch(%{project_root: root, branch: branch}) do
    if branch in ["main", "master", "trunk"] do
      :ok
    else
      case JobsiteGit.delete_branch(root, branch) do
        :ok ->
          :ok

        {:error, %JobsiteError{details: %{reason: output}}} ->
          {:error, {:branch_delete_failed, branch, output}}
      end
    end
  end

  # Secondary worktrees must still exist and resolve a HEAD at every phase
  # start (`reuse_run_worktree/2`'s hard-failure rule, per repository). Their
  # `base_ref` is NOT refreshed: it is the point the repository's PR is cut
  # from, fixed at creation.
  defp verify_secondary_worktrees(state) do
    state
    |> secondary_run_worktrees()
    |> Enum.reduce_while(:ok, fn record, :ok ->
      case reuse_run_worktree(record, record.worktree_path) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Every run worktree other than the primary, in repository-id order.
  defp secondary_run_worktrees(state) do
    primary_id = primary_repo_id(state)

    state
    |> Map.get(:run_worktrees, %{})
    |> Enum.reject(fn {repo_id, _record} -> repo_id == primary_id end)
    |> Enum.sort_by(fn {repo_id, _record} -> repo_id end)
    |> Enum.map(fn {_repo_id, record} -> record end)
  end

  defp primary_repo_id(state) do
    case Map.get(state, :run_repos) do
      %{primary: %{id: id}} -> id
      _ -> ForemanServer.Projects.RepoValidation.primary_id()
    end
  end

  # `state.run_worktrees`: repository id => worktree record, the primary
  # included (`state.run_worktree` stays the primary's alias). Rebuilt from the
  # run's worktree projection - the registry of a run's repositories - so a
  # worktree attached by another process is visible without a state message.
  defp load_run_worktrees(state) do
    case Map.get(state, :run_worktree) do
      nil ->
        state

      primary ->
        secondaries =
          for %{repo_id: repo_id, status: "created"} = entry <-
                ProjectionStore.worktrees_for_run(state.run_id),
              is_binary(repo_id),
              into: %{} do
            {repo_id, record_from_entry(entry, primary)}
          end

        Map.put(state, :run_worktrees, Map.put(secondaries, primary_repo_id(state), primary))
    end
  end

  defp record_from_entry(entry, primary) do
    %{
      operation_id: entry.operation_id,
      worktree_path: entry.worktree_path,
      branch: entry.branch,
      base_ref: entry.base_ref,
      project_root: entry.repo_path,
      project_id: entry.project_id,
      implementation_key: nil,
      trd_scope: nil,
      cleanup: primary.cleanup,
      repo_id: entry.repo_id
    }
  end

  # The base a run's worktree is cut from, exactly as provisioning computes it: the resolved base
  # (`resolve_run_base/3`), replaced by the tip of the task's `source_branch` when it has one
  # (`apply_source_branch/4`). Provisioning and the resume pre-check both use this one function,
  # so a base the pre-check accepts is a base provisioning can use.
  defp resolve_provisioned_base(state, spec) do
    with {:ok, project_root, base_ref, implementation_key, trd_scope} <-
           resolve_run_base(state, spec, :origin_tip),
         {:ok, base_ref} <- apply_source_branch(state, project_root, base_ref, implementation_key) do
      {:ok, project_root, base_ref, implementation_key, trd_scope}
    end
  end

  # An ImplementationContext is detected by the presence of the values it
  # freezes, not by the workflow name, so a run either has all of them or is
  # treated as having none. A partially-populated plan context is a hard error
  # rather than a silent fall back to the project checkout, because pinning an
  # implementation run to `HEAD` instead of its frozen revision is exactly the
  # plausible-looking wrong answer AGENTS.md 5.2 forbids.
  defp resolve_run_base(state, spec, mode) do
    plan_context = state.plan_context || %{}

    case fetch_string(plan_context, "source_revision") do
      {:ok, source_revision} ->
        with {:ok, project_root} <- fetch_string(plan_context, "project_root"),
             :ok <- assert_base_matches(spec, source_revision, project_root),
             {:ok, implementation_key} <- fetch_string(plan_context, "implementation_key"),
             :ok <- assert_trd_scope_prereqs(plan_context, implementation_key) do
          {:ok, project_root, source_revision, implementation_key,
           compute_trd_scope(plan_context, implementation_key)}
        end

      {:error, _} ->
        with {:ok, project_id} <- fetch_project_id(state),
             {:ok, project_root} <- default_project_root(project_id, state),
             :ok <- assert_git_repo(project_root),
             {:ok, base_ref} <- resolve_declared_base(state, spec, project_root, mode) do
          {:ok, project_root, base_ref, nil, nil}
        end
    end
  end

  defp resolve_declared_base(state, spec, project_root, mode) do
    case Map.get(spec, :base) do
      declared when is_binary(declared) and declared != "" ->
        case resolve_revision(project_root, declared) do
          {:ok, sha} -> {:ok, sha}
          {:error, reason} -> {:error, {:worktree_base_unresolvable, declared, reason}}
        end

      _ ->
        resolve_origin_base(state, project_root, mode)
    end
  end

  # A run with no declared base is cut from the REMOTE tip of its base branch: the
  # shared checkout's HEAD can be arbitrarily behind `origin/<branch>`, and a PR cut
  # from a stale base is a stale PR (bead foreman-y2zoc).
  #
  # The branch that is fetched is the run's RECORDED base branch — the branch its PR
  # targets — not a fresh read of the checkout: a checkout switched between recording
  # and provisioning must not move the run onto a branch its PR does not name.
  defp resolve_origin_base(state, project_root, mode) do
    case source_branch(state) do
      branch when is_binary(branch) ->
        # The run names the branch to cut from. It is a local branch and is never
        # fetched; `apply_source_branch/4` replaces the base with its local tip.
        resolve_revision(project_root, "HEAD")

      _ ->
        case mode do
          # The caller throws the base away: a remote round trip would buy it nothing.
          :local_only ->
            resolve_revision(project_root, "HEAD")

          :origin_tip ->
            case recorded_base_branch(state, project_root) do
              {:ok, branch} -> origin_base(state, project_root, "origin", branch)
              {:error, reason} -> {:error, {:run_base_branch_unresolvable, reason}}
            end
        end
    end
  end

  # The branch the run's PR targets: what the run recorded when it started, then the
  # persisted projection (a resumed executor reads the branch the first attempt
  # resolved), and only then the checkout's current branch.
  defp recorded_base_branch(state, project_root) do
    case run_base_branch(state) do
      {:ok, branch} ->
        {:ok, branch}

      {:error, _reason} ->
        case persisted_run_base_branch(state.run_id) do
          {:ok, branch} -> {:ok, branch}
          :error -> checkout_branch(project_root)
        end
    end
  end

  # The remote's tip is the base when the remote can be read. A remote that answers
  # but does not carry the branch is a typed refusal: the PR would name a base the run
  # was not cut from. When there is no remote tip to cut from (no `origin` at all, a
  # remote that cannot be read, a fetch that fails against a readable remote) the run is
  # cut from the LOCAL tip of the branch its PR names (`cut_from_local_base/5`): a run
  # must not die because the network is down.
  defp origin_base(state, project_root, remote, branch) do
    case JobsiteGit.fetch_remote_tip(project_root, remote, branch) do
      {:ok, sha} ->
        {:ok, sha}

      {:error, {:remote_branch_missing, ^remote, ^branch}} ->
        {:error, {:origin_base_missing, remote, branch}}

      {:error, :no_remote} ->
        cut_from_local_base(state, project_root, remote, branch, :no_remote)

      {:error, {:fetch_failed, ^remote, ^branch, %JobsiteError{} = reason}} ->
        cut_from_local_base(state, project_root, remote, branch, {:fetch_failed, reason})

      {:error, {:remote_unreadable, ^remote, ^branch}} ->
        cut_from_local_base(state, project_root, remote, branch, :remote_unreadable)

      {:error, %JobsiteError{} = reason} ->
        cut_from_local_base(state, project_root, remote, branch, {:git_error, reason})
    end
  end

  # The base a run is cut from when `origin` gives none: the LOCAL tip of the base
  # branch the run's PR names, which may be behind `origin`. The checkout's HEAD is
  # not a fallback: it can be another branch than the one the PR targets. A recorded
  # branch the checkout does not have is a typed failure, never HEAD.
  defp cut_from_local_base(state, project_root, remote, branch, reason) do
    case resolve_revision(project_root, "refs/heads/" <> branch) do
      {:ok, sha} ->
        report_local_base(state, project_root, remote, branch, sha, reason)
        {:ok, sha}

      {:error, local_reason} ->
        {:error, {:local_base_branch_unresolvable, branch, project_root, local_reason}}
    end
  end

  # No `origin` configured is a supported shape (an operator workspace that was never
  # pushed; `git.no_remote` recommends a remote) and nothing there can be stale, so it
  # is a fact: logged, not a warning, and nothing is recorded on the run.
  defp report_local_base(state, project_root, remote, branch, sha, :no_remote) do
    Logger.info(
      "RunExecutor #{state.run_id} has no #{remote} remote in #{project_root}; cutting the run from the local #{branch} (#{sha})",
      run_id: state.run_id,
      operation: "run_executor.origin_base",
      outcome: "local_only"
    )
  end

  # A remote that exists but could not give its tip is a degradation: the base may be
  # behind `origin/<branch>` and a stale PR looks like any other. It is logged AND
  # recorded on the run (bead foreman-k9g4n), so the operator who reads the run sees it.
  defp report_local_base(state, project_root, remote, branch, sha, reason) do
    Logger.warning(
      "RunExecutor #{state.run_id} could not fetch #{remote}/#{branch} in #{project_root} (#{inspect(reason)}); cutting the run from the local #{branch} (#{sha}) instead",
      run_id: state.run_id,
      operation: "run_executor.origin_base",
      outcome: "degraded",
      reason: inspect(reason)
    )

    record_local_base(state, remote, branch, sha, reason)
  end

  # The run's inbox is the operator-facing run channel (`foreman_inbox_get`). The
  # command id is the run's, so the resume pre-check and the provisioning that follows
  # it record one note between them. A failed record is logged and does not fail the
  # run: the warning above already carries the same facts.
  defp record_local_base(state, remote, branch, sha, reason) do
    body =
      "Foreman could not fetch #{remote}/#{branch} for this run (#{origin_base_cause(reason)}), " <>
        "so the run was cut from the local #{branch} at #{String.slice(sha, 0, 12)}, which may be " <>
        "behind #{remote}/#{branch}. A pull request from this run may be based on a stale tree."

    result =
      CommandGateway.dispatch_system(%{
        type: "inbox.send",
        command_id: "run_executor:origin-base:" <> state.run_id,
        aggregate_id: "inbox:" <> state.run_id,
        payload: %{
          run_id: state.run_id,
          message_id: "origin-base-" <> state.run_id,
          body: body,
          metadata: %{source: "run_executor", operation: "origin_base", outcome: "degraded"}
        }
      })

    case result do
      {:ok, _} ->
        :ok

      {:error, failure} ->
        log_local_base_not_recorded(state, failure)

      {:error, failure, _detail} ->
        log_local_base_not_recorded(state, failure)
    end
  end

  defp log_local_base_not_recorded(state, failure) do
    Logger.warning(
      "RunExecutor #{state.run_id} could not record on the run that it was cut from the local base branch: #{inspect(failure)}",
      run_id: state.run_id,
      operation: "run_executor.origin_base",
      outcome: "error",
      reason: inspect(failure)
    )
  end

  defp origin_base_cause(:remote_unreadable),
    do: "the remote could not be read: offline, authentication or timeout"

  defp origin_base_cause({:fetch_failed, %JobsiteError{}}), do: "the fetch failed"
  defp origin_base_cause({:git_error, %JobsiteError{}}), do: "the fetched tip could not be read"

  # `adopt --continue --from-source-branch`: the run is cut from the tip of its task's `source_branch`, a
  # LOCAL branch of the repository the worktree is cut in, in place of that checkout's `HEAD` (or of a
  # base the workflow declares: the operator asked for this branch by name). A branch that is not there
  # is a typed failure, never `HEAD`. It cannot be combined with an ImplementationContext, whose
  # frozen `source_revision` is the base by definition; `implementation_key` is set exactly then.
  defp apply_source_branch(state, project_root, base_ref, implementation_key) do
    case source_branch(state) do
      nil ->
        {:ok, base_ref}

      branch when is_binary(implementation_key) ->
        {:error, {:source_branch_conflicts_with_implementation_context, branch}}

      branch ->
        case resolve_revision(project_root, "refs/heads/" <> branch) do
          {:ok, sha} -> {:ok, sha}
          {:error, _reason} -> {:error, {:source_branch_not_found, branch, project_root}}
        end
    end
  end

  # The run's single worktree lives at one leaf directory under
  # `~/.foreman/worktrees/<project_id>/<task_id>/<run_id>/`, so the path is
  # deterministic and auditable from the operator-facing task id plus run id.
  # The workflow may name that leaf with `worktree: path:`; the default is
  # `workspace`.
  #
  # This replaced `default_worktree_path_for/3` and `worktree_path_for/4`, which
  # appended a per-phase slug because each phase had its own worktree. Along with
  # them went `phase_lineage_base_ref/2`, which resolved a phase's base by
  # looking up the PREVIOUS phase's branch tip so committed artifacts would flow
  # forward. With one worktree per run there is no predecessor to chain from and
  # nothing to flow between: later phases open the same checkout on the same
  # branch and read their inputs as ordinary files. The "documents new in THIS
  # phase" property the chained base existed to preserve is now supplied by
  # `reuse_run_worktree/2`, which refreshes `base_ref` to the shared checkout's
  # HEAD at each phase start.
  defp run_worktree_path(project_id, %{run_id: run_id} = state, spec) do
    task_id = worktree_task_id(state)

    leaf =
      case Map.get(spec, :path) do
        path when is_binary(path) and path != "" -> render_worktree_template(path, state)
        _ -> nil
      end

    RunWorktreeLayout.path(project_id, task_id, run_id, :primary, leaf)
  end

  # Resolve the project_root for default-on worktrees. Prefers
  # `state.task.working_directory` (set for plan tasks) and falls back to
  # the project's registered path on disk (set for work requests via
  # `foreman project create --path ...`).
  defp default_project_root(project_id, state) do
    case primary_override_path(state) do
      nil -> registered_default_project_root(project_id, state)
      path -> {:ok, path}
    end
  end

  defp registered_default_project_root(project_id, state) do
    home = System.fetch_env!("HOME")
    project_root = working_directory(state.task)

    case project_root do
      dir when is_binary(dir) and dir != "" and dir != home ->
        {:ok, dir}

      _ ->
        case ProjectionStore.project_projection(project_id) do
          %{path: path} when is_binary(path) and path != "" ->
            {:ok, path}

          nil ->
            {:error, :project_not_found}

          _ ->
            {:error, :project_path_missing}
        end
    end
  end

  # Confirm project_root is a git working tree before resolving HEAD
  # against it. `git rev-parse --verify HEAD^{commit}` returns
  # :unresolvable_revision for a non-repo directory.
  defp assert_git_repo(project_root) do
    case System.cmd("git", ["-C", project_root, "rev-parse", "--git-dir"], stderr_to_stdout: true) do
      {_out, 0} -> :ok
      _ -> {:error, {:not_a_git_repo, project_root}}
    end
  end

  # Per TRD Decision 10, the Beads workflow requires `trd_path` to be frozen
  # in plan_context so `TRD_SCOPE` can be derived deterministically. If
  # `BEADS_DB` is set but `trd_path` is missing or `implementation_key` is
  # not a full hex SHA, fail closed at provisioning rather than exporting
  # an empty scope that the skill cannot defend against.
  defp assert_trd_scope_prereqs(plan_context, implementation_key) do
    cond do
      beads_db_path(plan_context) in [nil, ""] ->
        :ok

      trd_path(plan_context) in [nil, ""] ->
        {:error, {:plan_context_missing, "trd_path"}}

      not valid_hex?(implementation_key) ->
        {:error, {:plan_context_missing, "implementation_key"}}

      true ->
        :ok
    end
  end

  defp compute_trd_scope(plan_context, implementation_key) do
    case beads_db_path(plan_context) do
      path when is_binary(path) and path != "" ->
        slug = trd_slug(plan_context)
        key_prefix = String.slice(implementation_key, 0, 12)
        slug <> "-" <> key_prefix

      _ ->
        nil
    end
  end

  defp trd_slug(plan_context) do
    plan_context
    |> trd_path()
    |> Path.basename()
    |> Path.rootname()
    |> String.downcase()
    |> sanitize_slug()
  end

  # Canonical slug alphabet for shell-safe, bead-title-safe scope tags:
  # `[a-z0-9-]` only. Operators who name TRDs with uppercase letters,
  # spaces, dots, or underscores get those folded to `-`. The slug is a
  # human-readable scope tag, not an identity claim; the upstream
  # `implementation_key` is the binding identity.
  defp sanitize_slug(value) when is_binary(value) do
    value
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp sanitize_slug(_), do: ""

  defp trd_path(plan_context) do
    Map.get(plan_context, "trd_path") || Map.get(plan_context, :trd_path) || ""
  end

  defp valid_hex?(value) when is_binary(value) do
    String.match?(value, ~r/\A[0-9a-fA-F]{64}\z/)
  end

  defp valid_hex?(_), do: false

  defp assert_base_matches(worktree, source_revision, project_root) do
    case Map.get(worktree, :base) do
      nil ->
        :ok

      declared when is_binary(declared) and declared != "" ->
        case resolve_revision(project_root, declared) do
          {:ok, ^source_revision} ->
            :ok

          {:ok, other_sha} ->
            {:error, {:worktree_base_mismatch, declared, other_sha, source_revision}}

          {:error, reason} ->
            {:error, {:worktree_base_unresolvable, declared, reason}}
        end

      _ ->
        :ok
    end
  end

  # Resolve a branch name, tag, or SHA to the commit SHA it points at.
  # `git rev-parse --verify <ref>^{commit}` exits non-zero for refs that
  # do not exist in the repository, returning the resolved commit for
  # branches, tags, and SHAs alike.
  defp resolve_revision(repo_path, ref) do
    args = ["-C", repo_path, "rev-parse", "--verify", "#{ref}^{commit}"]

    case System.cmd("git", args, stderr_to_stdout: true) do
      {sha, 0} when is_binary(sha) ->
        normalized = sha |> String.trim() |> String.downcase()
        if normalized == "", do: {:error, :empty_revision}, else: {:ok, normalized}

      {_output, _code} ->
        # Fall back to accepting the literal as a SHA when git can't
        # dereference it (e.g. shallow clone). Equality with the frozen
        # revision still enforces the TRD invariant.
        trimmed = String.trim(ref)

        if String.match?(trimmed, ~r/^[0-9a-f]{7,64}$/),
          do: {:ok, String.downcase(trimmed)},
          else: {:error, :unresolvable_revision}
    end
  end

  defp fetch_string(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:plan_context_missing, key}}
    end
  end

  defp fetch_project_id(state) do
    case project_id(state) do
      nil -> {:error, :project_id_missing}
      "" -> {:error, :project_id_missing}
      pid when is_binary(pid) -> {:ok, pid}
      pid -> {:error, {:project_id_malformed, pid}}
    end
  end

  # Validates that a path identifier (task_id, project_id, run_id) is safe for use
  # in filesystem paths. Rejects identifiers containing path separators, traversal
  # segments, or other unsafe characters that could escape the intended directory
  # hierarchy or cause shell/path interpretation issues.
  defp assert_safe_path_identifier(identifier) do
    cond do
      # Reject an empty identifier: an empty run_id would collide every such
      # run on the same `wt-` operation id, and any empty segment would drop a
      # component from the worktree path (CodeRabbit review).
      identifier == "" ->
        {:error, {:unsafe_path_identifier, identifier, "empty identifier"}}

      # Reject traversal segments
      identifier in [".", ".."] ->
        {:error, {:unsafe_path_identifier, identifier, "traversal segment"}}

      # Reject path separators (forward and back slash)
      String.contains?(identifier, ["/", "\\"]) ->
        {:error, {:unsafe_path_identifier, identifier, "contains path separator"}}

      # Reject C0 control characters (0x00-0x1F), DEL (0x7F), and the C1
      # control range (0x80-0x9F) — not just the null byte, matching the
      # "or other unsafe characters" scope documented above (CodeRabbit
      # review: DEL was previously excluded from the range).
      String.match?(identifier, ~r/[\x00-\x1F\x7F-\x9F]/) ->
        {:error, {:unsafe_path_identifier, identifier, "contains control character"}}

      true ->
        :ok
    end
  end

  # Whether the run's worktree directory is removed once the run finalizes.
  # Declared per manifest as `cleanup: always | never` inside a `worktree:`
  # block.
  #
  # The default is `never`. `:always` was too aggressive: it deleted the
  # checkout at the phase boundary, so a document the agent had written but not
  # committed vanished before anything could propose it, leaving AutoPR with
  # zero commits.
  #
  # An in-flight attempt at that fix instead read a NEW `:clean_worktree` key
  # and stopped reading `:cleanup` at all. That silently orphaned the
  # `cleanup: never` already declared by `implement-trd.yaml` and
  # `implement-trd-beads.yaml` — the declaration kept parsing, kept appearing in
  # the manifest, and controlled nothing. It only escaped notice because the new
  # default happened to agree with it. `:cleanup` is the manifest key; there is
  # no second spelling (AGENTS.md 5.4).
  #
  # `clean_worktree` is NOT a manifest key and never was: it is the
  # `VcsAdapter` operation name for removing a worktree
  # (`VcsAdapter.Default.clean_worktree/2`, dispatched from
  # `Worktree.clean/1`). The in-flight change also added it to
  # `PhaseSpec.@worktree_fields`, where it normalized a key no module read —
  # dead plumbing, removed with this fix.
  #
  # `on_success` is a real third value, not a synonym for `always`: the
  # worktree is reclaimed when the run finalizes successfully and RETAINED when
  # it fails, so a failed run's checkout survives for forensics. The
  # `Interpreter` has validated it as legal since the block was introduced,
  # while this function matched only `"never"` and sent everything else —
  # `on_success` included — to `:always`. A manifest asking to keep the
  # checkout on failure therefore had it deleted, silently doing the opposite
  # of what it declared on exactly the path where the evidence mattered.
  #
  # An unrecognized value is a hard failure, not a silent fall back to the
  # default (AGENTS.md 5.2/5.3): `cleanup: allways` must not read as a working
  # declaration that quietly does the opposite of what it says.
  defp worktree_cleanup(worktree) do
    case Map.get(worktree, :cleanup) do
      nil -> {:ok, :never}
      "never" -> {:ok, :never}
      :never -> {:ok, :never}
      "always" -> {:ok, :always}
      :always -> {:ok, :always}
      "on_success" -> {:ok, :on_success}
      :on_success -> {:ok, :on_success}
      other -> {:error, {:worktree_cleanup_invalid, other}}
    end
  end

  # `{run_id}` and `{task_id}` are placeholders. `{phase}` was dropped with the
  # move to a workflow-level, run-scoped worktree: it named a per-phase branch
  # and directory that no longer exist.
  defp render_worktree_template(template, state) when is_map(state) do
    RunWorktreeLayout.render(template, worktree_task_id(state), state.run_id)
  end

  # Containment check: the rendered worktree path MUST resolve to a
  # location under `~/.foreman/worktrees/<project_id>/<task_id>/<run_id>/`.
  # This guards against template payloads that smuggle `..` segments through
  # placeholders or that render to absolute paths.
  defp assert_worktree_path_contained(project_id, %{run_id: run_id} = state, worktree_path) do
    task_id = worktree_task_id(state)

    if RunWorktreeLayout.contained?(project_id, task_id, run_id, worktree_path) do
      :ok
    else
      expected_root = project_id |> RunWorktreeLayout.run_root(task_id, run_id) |> Path.expand()
      {:error, {:worktree_path_escape, expected_root, Path.expand(worktree_path)}}
    end
  end

  defp ensure_worktree_parent_dir(worktree_path) do
    parent = Path.dirname(worktree_path)

    case File.mkdir_p(parent) do
      :ok -> :ok
      {:error, reason} -> {:error, {:worktree_parent_mkdir_failed, parent, reason}}
    end
  end

  # Commits whatever the phase produced into the run's worktree. Foreman owns
  # the worktree, so Foreman owns the commit: an agent that writes files without
  # committing them still leaves the run with a proposable branch, and the next
  # phase's `base_ref` (the shared checkout's HEAD) advances to exactly what
  # this phase produced, which is what keeps the discovery gate scoped per
  # phase.
  #
  # A clean tree is `{:ok, :nothing_to_commit}` and creates no commit, so AutoPR
  # still opens a PR only when there is real work — never a phantom empty commit.
  #
  # Every other git failure is `{:error, …}`. The first implementation returned
  # `{:ok, :skipped_no_worktree}` for a failed `git add`, a missing
  # `project_root`, a non-zero `git commit`, and an unrecognized exit code
  # alike, so a phase whose work was never committed completed as a success and
  # AutoPR silently had nothing to propose — exactly the plausible-looking
  # success AGENTS.md 5.2 forbids.
  defp commit_phase_worktree(_state, _phase_spec, _phase_index, :no_worktree),
    do: {:ok, :no_worktree}

  defp commit_phase_worktree(_state, _phase_spec, _phase_index, nil), do: {:ok, :no_worktree}

  defp commit_phase_worktree(state, phase_spec, phase_index, %{worktree_path: path})
       when is_binary(path) and path != "" do
    if phase_commits?(phase_spec) do
      primary = commit_dirty_worktree(state, phase_index, path)

      case {primary, commit_secondary_worktrees(state, phase_spec, phase_index)} do
        {{:ok, _}, {:error, _} = secondary_error} -> secondary_error
        {primary_result, _secondaries} -> primary_result
      end
    else
      # `commit: false` — the phase's work stays in the worktree for a later
      # phase to commit. Nothing is inspected and nothing is staged.
      #
      # Load-time validation no longer proves a later phase commits. That claim
      # was true of the unconditional refusal this replaced, and is now FALSE:
      # `Interpreter.validate_commit_cleanup!/3` refuses only the manifest whose
      # deferred work would be DESTROYED by `cleanup: always`/`on_success`. Under
      # `cleanup: never` the work may legitimately be stranded in the retained
      # worktree, which is what `warn_uncommitted_work/1` reports at run
      # terminal. Nor does load time prove anything about discovery gates: the
      # `requiredFile` clause that made deferral and discovery mutually exclusive
      # was deleted, since it forbade the batching this tag exists to provide.
      Logger.info(
        "RunExecutor #{state.run_id} phase #{phase_index} declares commit: false, deferring"
      )

      {:ok, :commit_deferred}
    end
  end

  # A worktree record without a usable path is a programming error, not a
  # condition to absorb: `maybe_create_worktree/3` returns either `nil` or a
  # record whose `:worktree_path` is a non-empty binary (AGENTS.md 5.3).
  defp commit_phase_worktree(_state, _phase_spec, phase_index, record) do
    raise ArgumentError,
          "phase #{phase_index} worktree record carries no worktree_path: #{inspect(record)}"
  end

  # Foreman owns every run worktree, so it commits every one (E12): the engine's
  # `:commit` step commits the primary only, and this commits each secondary
  # right after it (`phase_finish/5`) or at a pause. All repositories are
  # attempted; the first failure is returned and fails the phase. A run with no
  # secondary worktree returns `:ok` without inspecting anything.
  defp commit_secondary_worktrees(state, phase_spec, phase_index) do
    case secondary_run_worktrees(state) do
      [] ->
        :ok

      records ->
        if phase_commits?(phase_spec) do
          records
          |> Enum.map(&commit_dirty_worktree(state, phase_index, &1.worktree_path))
          |> Enum.find(:ok, &match?({:error, _}, &1))
        else
          :ok
        end
    end
  end

  # Absent defaults to committing. That preserves the behavior from when the
  # commit was unconditional, and it keeps the two invariants deferral can
  # break (per-phase discovery scoping, AutoPR's commits-only gate) intact for
  # every manifest that says nothing — including the seven bundled workflows
  # that declare no `commit:` at all. Only an explicit `false` defers.
  #
  # A non-boolean cannot arrive here: `Interpreter.validate_commit_value!/3`
  # rejects it at load. This is a total match over `true | false | nil` rather
  # than a truthiness test so a value that somehow bypassed that boundary
  # raises instead of being silently coerced (AGENTS.md 5.2).
  defp phase_commits?(phase_spec) do
    case Map.get(phase_spec, :commit) do
      nil -> true
      true -> true
      false -> false
    end
  end

  @doc false
  # Test-only. `phase_commits?/1` is the single place the absent-means-commit
  # default lives, and it reads the ATOM `:commit` on a NORMALIZED PhaseSpec —
  # not the string-keyed manifest map. A test that hands it a raw parsed phase
  # gets `nil` for every input and passes vacuously, so the export exists to
  # make callers go through `PhaseSpec.normalize/1` as production does.
  def __phase_commits_for_test__(phase_spec), do: phase_commits?(phase_spec)

  @doc false
  def __failure_policy_for_test__(phase_spec) do
    AgentRuntime.FailurePolicy.resolve(
      phase_spec_name(phase_spec),
      phase_timeout_opts(phase_spec)
    )
  end

  # Delegates to `Exec.Git.commit_all/3`, the one implementation of
  # status → add → commit shared with the engine's `:commit` step. Its typed
  # error names the failing git step (`:stage`), which this maps back onto
  # the `{:phase_commit_status_failed | :phase_commit_failed, path, reason}`
  # tuples callers match on.
  defp commit_dirty_worktree(state, phase_index, path) do
    case JobsiteGit.commit_all(path, "Foreman run #{state.run_id} phase #{phase_index}") do
      {:ok, :nothing_to_commit} ->
        Logger.info(
          "RunExecutor #{state.run_id} phase #{phase_index} worktree clean, nothing to commit"
        )

        {:ok, :nothing_to_commit}

      {:ok, :committed} ->
        Logger.info("RunExecutor #{state.run_id} phase #{phase_index} committed worktree #{path}")
        {:ok, :committed}

      {:error, %JobsiteError{details: %{stage: :status, reason: reason}}} ->
        {:error, {:phase_commit_status_failed, path, reason}}

      {:error, %JobsiteError{details: %{reason: reason}}} ->
        {:error, {:phase_commit_failed, path, reason}}
    end
  end

  # The run's worktree is reclaimed once, when the run reaches a terminal state,
  # and only if the manifest asked for it. The declaration decides which
  # outcomes reclaim (default `never`):
  #
  #   * `never`      — never reclaimed here; `RunDeleted` still fans out to
  #                    `Worktree.clean_for_run/1`.
  #   * `always`     — reclaimed on success and on failure.
  #   * `on_success` — reclaimed on success only, so a failed run's checkout
  #                    survives for forensics.
  #
  # This replaced `cleanup_phase_worktree/4`, which ran in an `after` clause at
  # every phase boundary. With one worktree per run that is actively wrong: it
  # would delete the checkout the next phase is about to continue in.
  defp cleanup_run_worktree(state, outcome, keep_repo_ids \\ [])
       when outcome in [:success, :failure] do
    _ = ForemanServer.Review.Capture.close_run(state, outcome)

    # A failed run's agent can outlive it: when its exec-port dies while this
    # server stays up (`:port_closed`), the agent is re-parented to pid 1 and
    # keeps editing a worktree no run owns. Reaped here, before cleanup
    # reclaims the checkout, by the same cwd-inside-worktree + ppid-1 match
    # the resume path uses.
    if outcome == :failure, do: reap_run_agents(state, "failed")

    warn_uncommitted_work(state)

    case Map.get(state, :run_worktree) do
      nil ->
        :ok

      primary ->
        # Every repository, the primary first; a failing one never stops the
        # rest, and the failures are aggregated.
        failures =
          [primary | secondary_run_worktrees(state)]
          |> Enum.reject(&(record_repo_id(state, &1) in keep_repo_ids))
          |> Enum.filter(&reclaim_run_worktree?(&1, outcome))
          |> Enum.flat_map(fn record ->
            case do_clean_run_worktree(state, record) do
              :ok -> []
              {:error, reason} -> [{Map.get(record, :repo_id), reason, record}]
            end
          end)

        # A worktree that survives cleanup holds work `git worktree remove` refused to
        # destroy. It stays on disk, so the run says so: warning + `RunWorktreeRetained`
        # naming the path (foreman-gr27), not only a `VcsOperationFailed` nobody reads.
        Enum.each(failures, fn {_repo_id, reason, record} ->
          record_worktree_retained(state, record, reason)
        end)

        if failures == [],
          do: :ok,
          else:
            {:error,
             {:worktree_cleanup_failed,
              Enum.map(failures, fn {repo_id, reason, _record} -> {repo_id, reason} end)}}
    end
  end

  # The run-level record of a worktree cleanup could not remove. A failed dispatch is logged
  # with the path, never raised: the run's own outcome is already decided.
  defp record_worktree_retained(state, record, reason) do
    path = Map.get(record, :worktree_path)
    repo_id = record_repo_id(state, record)
    rendered = inspect(reason)

    Logger.warning(
      "RunExecutor #{state.run_id} worktree retained at #{path} (repository #{repo_id}): " <>
        "cleanup refused: #{rendered}. The directory stays on disk until an operator removes it."
    )

    if is_binary(path) and path != "" do
      case CommandGateway.dispatch_system(%{
             type: "run.worktree_retained",
             command_id: Identity.run_worktree_retained_command_id(state.run_id, repo_id, path),
             aggregate_id: "run:#{state.run_id}",
             payload: %{
               run_id: state.run_id,
               repo_id: repo_id,
               path: path,
               reason: rendered,
               at: System.system_time(:millisecond)
             }
           }) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "RunExecutor #{state.run_id} retained worktree #{path} NOT recorded on the run: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  # `run.cancel` stops the agent through the harness (`RunControl.cancel_agent/1`), which signals
  # it and reports the run cancelled at once. The tool processes the agent started (pi runs each
  # in a session of its own, so the signal to the agent's group never reaches them) are orphans -
  # ppid 1, what `OrphanReaper` matches - only once the agent is gone: wait for that, then sweep
  # the run's worktrees. Without the wait the sweep finds them still parented to a live agent
  # and they outlive the run, running in a worktree nobody owns.
  defp reap_cancelled_run_agents(state) do
    await_agent_exit(state)
    reap_run_agents(state, "cancelled")
  end

  defp await_agent_exit(state) do
    case RunControl.agent_run_id(state.run_id) do
      {:error, :no_agent} ->
        :ok

      {:ok, harness_run_id} ->
        case JidoHarness.Driver.await_exit(harness_run_id) do
          :ok ->
            :ok

          {:error, :timeout} ->
            Logger.warning(
              "RunExecutor #{state.run_id} agent #{harness_run_id} was still running when the cancel wait ran out; sweeping its worktrees anyway",
              run_id: state.run_id,
              operation: "run_executor.reap_cancelled"
            )
        end
    end
  end

  # `ended` names how the run ended, for the log line.
  defp reap_run_agents(state, ended) when ended in ["failed", "cancelled"] do
    case Map.get(state, :run_worktree) do
      nil ->
        :ok

      primary ->
        for %{worktree_path: path} <- [primary | secondary_run_worktrees(state)],
            is_binary(path) and path != "" do
          case OrphanReaper.reap(path) do
            {:ok, _reaped} ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "RunExecutor #{state.run_id} could not reap agents orphaned by the #{ended} run in #{path}: #{inspect(reason)}",
                run_id: state.run_id,
                operation: "run_executor.reap_#{ended}"
              )
          end
        end

        :ok
    end
  end

  # A repository of a multi-repository run whose PR could not be created keeps its
  # worktree: `run.pr.retry` pushes from it. Cleanup is deferred, not skipped - the
  # retry reclaims it once the PR exists. A single-repository run reclaims as ever.
  defp pr_failed_repo_ids([_single]), do: []
  defp pr_failed_repo_ids(results), do: for({repo_id, {:error, _}} <- results, do: repo_id)

  defp record_repo_id(state, record), do: Map.get(record, :repo_id) || primary_repo_id(state)

  defp reclaim_run_worktree?(%{cleanup: :always}, _outcome), do: true
  defp reclaim_run_worktree?(%{cleanup: :on_success}, :success), do: true
  defp reclaim_run_worktree?(_record, _outcome), do: false

  # REQ-006. `Interpreter` refuses a manifest whose deferred work would be
  # DESTROYED by cleanup, because that is unsatisfiable; a manifest that merely
  # leaves work uncommitted in a retained worktree is legitimate and loads. The
  # consequence, though, is invisible: `AutoPR` gates on
  # `git rev-list --count base..head`, which counts commits only, so the run
  # reports success and simply produces no PR. Without this line the operator
  # has an absent PR and nothing anywhere attributing it.
  #
  # This replaced a LOAD-TIME raise on the same condition. The raise could not
  # distinguish "authored a review-staging workflow" from "made a mistake", so
  # it forbade the former outright. Warning here is strictly more informative
  # as well as more permissive: it fires against a real run, naming the phase.
  #
  # Emitted before cleanup and on every terminal path — including a run that
  # failed before reaching any committing phase, which is the case an
  # end-of-pipeline check would miss entirely, since the later committing phase
  # that would have absorbed the work never ran. That means the predicate reads
  # the phases that actually EXECUTED, not the whole manifest.
  defp warn_uncommitted_work(state) do
    executed = executed_phase_specs(state)

    case CommitDeferral.pending_phase_spec(executed) do
      nil ->
        :ok

      pending ->
        Logger.warning(
          "RunExecutor #{state.run_id} left work uncommitted: phase #{pending} " <>
            "(#{phase_spec_name(Enum.at(executed, pending))}) declared \"commit: false\" and no " <>
            "later phase that ran committed it. The changes remain in the run's worktree; " <>
            "AutoPR proposes commits only, so this run has no PR to show for that work."
        )

        # One warning per further repository, naming it: the operator needs to
        # know WHICH checkout holds the stranded work.
        for %{repo_id: repo_id, worktree_path: path} <- secondary_run_worktrees(state) do
          Logger.warning(
            "RunExecutor #{state.run_id} left work uncommitted in repository #{repo_id} " <>
              "(#{path}): phase #{pending} (#{phase_spec_name(Enum.at(executed, pending))}) " <>
              "declared \"commit: false\" and no later phase that ran committed it."
          )
        end

        :ok
    end
  end

  # Only the phases that RAN. A run that fails at phase 1 of 3 must be judged on
  # phase 1 alone: the manifest's later committing phase is not a defence for
  # work that was never absorbed because execution stopped first.
  #
  # `completed` holds phase INDICES, so the count of executed phases is the
  # highest index reached plus one — not `length/1`, which would undercount if
  # an index were ever recorded out of order.
  defp executed_phase_specs(state) do
    specs = Map.get(state, :phase_specs) || []

    case Map.get(state, :completed) || [] do
      [] -> []
      completed -> Enum.take(specs, Enum.max(completed) + 1)
    end
  end

  defp do_clean_run_worktree(state, record) do
    _ = unbind_vfs(state.run_id)

    Worktree.clean(%{
      operation_id: record.operation_id,
      project_id: record.project_id,
      run_id: state.run_id,
      phase_id: Identity.phase_id(state.run_id, 1),
      repo_path: record.project_root
    })
    |> case do
      :ok ->
        :ok

      {:ok, :already_cleaned} ->
        :ok

      {:error, reason} = error ->
        Logger.warning(
          "RunExecutor #{state.run_id} worktree cleanup reported: #{inspect(reason)}"
        )

        error
    end
  end

  # Env injection (TRD Decision 9). Every phase gets the shell-session
  # export so the common non-worktree path can still bind to the
  # executor-owned shell lifecycle. Worktree-managed phases add the
  # remaining Foreman worktree markers below.
  # A `command:` phase never receives Foreman's rendered prompt — the command
  # string replaces it (see execute_agent/4) — so Foreman has no in-prompt
  # channel to tell the agent where it will look for the artifact. Agents wrote
  # to a convention they inferred while `ArtifactTemplate.describe/1` read the
  # path Foreman computed, so no run ever recorded an artifact. Export it.
  #
  # Consumed by the ensemble commands' `--foreman` path (Sunstone/ensemble,
  # `packages/development/commands/*.yaml`): when set, the phase report is
  # written to this exact path in addition to any repo-local report.
  defp artifact_path_for(state, phase_spec, index) do
    __MODULE__.ArtifactTemplate.path(state, phase_spec, prompt_phase_index(phase_spec, index))
  end

  defp foreman_env(state, nil, artifact_path, nil) do
    %{"FOREMAN_ARTIFACT_PATH" => artifact_path}
    |> put_plan_env(state, nil)
    |> maybe_put_shell_session_env(state)
  end

  defp foreman_env(state, nil, artifact_path, model) when is_binary(model) and model != "" do
    %{"FOREMAN_ARTIFACT_PATH" => artifact_path, "FOREMAN_MODEL" => model}
    |> put_plan_env(state, nil)
    |> maybe_put_shell_session_env(state)
  end

  defp foreman_env(state, worktree_record, artifact_path, nil) do
    plan_context = state.plan_context || %{}
    implementation_key = worktree_record.implementation_key || ""

    base_env =
      %{
        "FOREMAN_WORKTREE" => "1",
        "FOREMAN_RUN_ID" => state.run_id,
        "FOREMAN_WORKTREE_PATH" => worktree_record.worktree_path,
        "FOREMAN_EXPECTED_BRANCH" => worktree_record.branch,
        "FOREMAN_SOURCE_REVISION" => worktree_record.base_ref,
        "FOREMAN_IMPLEMENTATION_KEY" => implementation_key,
        "FOREMAN_ARTIFACT_PATH" => artifact_path
      }
      |> put_plan_env(state, worktree_record)
      |> maybe_put_base_branch_env(state)
      |> maybe_put_shell_session_env(state)
      |> put_repo_env(state, worktree_record)

    case Map.get(plan_context, "beads_database_path") do
      nil ->
        base_env

      "" ->
        base_env

      path ->
        case worktree_record.trd_scope do
          scope when is_binary(scope) and scope != "" ->
            base_env
            |> Map.put("BEADS_DB", path)
            |> Map.put("TRD_SCOPE", scope)

          other ->
            raise ArgumentError,
                  "missing TRD_SCOPE on worktree record " <>
                    "(beads_db_path=#{inspect(path)}, trd_scope=#{inspect(other)})"
        end
    end
  end

  defp foreman_env(state, worktree_record, artifact_path, model)
       when is_binary(model) and model != "" do
    plan_context = Map.put(state.plan_context || %{}, "FOREMAN_MODEL", model)
    implementation_key = worktree_record.implementation_key || ""

    base_env =
      %{
        "FOREMAN_WORKTREE" => "1",
        "FOREMAN_RUN_ID" => state.run_id,
        "FOREMAN_WORKTREE_PATH" => worktree_record.worktree_path,
        "FOREMAN_EXPECTED_BRANCH" => worktree_record.branch,
        "FOREMAN_SOURCE_REVISION" => worktree_record.base_ref,
        "FOREMAN_IMPLEMENTATION_KEY" => implementation_key,
        "FOREMAN_ARTIFACT_PATH" => artifact_path
      }
      |> put_plan_env(state, worktree_record)
      |> maybe_put_base_branch_env(state)
      |> maybe_put_foreman_model(model)
      |> maybe_put_shell_session_env(state)
      |> put_repo_env(state, worktree_record)

    case Map.get(plan_context, "beads_database_path") do
      nil ->
        base_env

      "" ->
        base_env

      path ->
        case worktree_record.trd_scope do
          scope when is_binary(scope) and scope != "" ->
            base_env
            |> Map.put("BEADS_DB", path)
            |> Map.put("TRD_SCOPE", scope)

          other ->
            raise ArgumentError,
                  "missing TRD_SCOPE on worktree record " <>
                    "(beads_db_path=#{inspect(path)}, trd_scope=#{inspect(other)})"
        end
    end
  end

  # The subject of the dispatched task, and the document a previous phase
  # produced. A `command:` phase gets no rendered prompt — the prompt is
  # literally the command string — so env is the only channel Foreman has
  # to a `command:` agent.
  #
  # `FOREMAN_TASK_TITLE` / `FOREMAN_TASK_DESCRIPTION` are the authoritative
  # subject. Without them a plan agent has nothing to plan and infers a
  # topic from repository contents, which is how three consecutive runs all
  # produced a PRD about the same unrelated subject. `plan_subject_env/1`
  # is what `assert_plan_subject/3` checks before dispatch.
  #
  # `FOREMAN_SOURCE_PRD_PATH` is an INPUT: the PRD an earlier phase actually
  # wrote, discovered by `enforce_required_file/4` and threaded through the
  # plan context. It is absent on the phase that produces the PRD and
  # present for every phase after it, so `create-trd` consumes a named
  # document instead of guessing which file under `docs/PRD` is the one.
  # Deliberately NOT named `FOREMAN_PRD_PATH`: that variable meant "write
  # here", it is deleted, and reusing the name for "read here" would leave
  # two contradictory meanings in circulation.
  #
  # Every key is still omitted when its value is missing or empty — absent, never
  # blank — but plan_subject_env/1 falls back to state.task, so
  # FOREMAN_TASK_TITLE/FOREMAN_TASK_DESCRIPTION are exported for every workflow,
  # not only plan runs.
  defp maybe_put_driver_model(opts, model) when is_binary(model) and model != "" do
    Keyword.put(opts, :model, model)
  end

  defp maybe_put_driver_model(opts, _model), do: opts

  # The project's `thread_effort`, delivered as `reasoning_effort` only when the
  # resolved provider's adapter declares it as a normalized option. An
  # unsupported provider ignores it (one info log per launch) — never an error.
  defp maybe_put_driver_effort(opts, state, request) do
    case project_setting(state, :thread_effort) do
      nil ->
        opts

      effort ->
        provider = JidoHarness.request_provider(request)

        if provider_supports_reasoning_effort?(provider) do
          Keyword.put(opts, :reasoning_effort, String.to_existing_atom(effort))
        else
          Logger.info("reasoning_effort ignored for provider #{provider}",
            run_id: state.run_id,
            operation: "run_executor.thread_effort",
            outcome: "ignored"
          )

          opts
        end
    end
  end

  defp provider_supports_reasoning_effort?(provider) when is_atom(provider) do
    case Jido.Harness.Registry.spec(provider) do
      {:ok, spec} -> :reasoning_effort in spec.normalized_options
      {:error, _} -> false
    end
  end

  defp provider_supports_reasoning_effort?(_provider), do: false

  # Project settings are read ONCE when the executor starts and latched in
  # state, so preflight and every phase launch agree. A resumed run starts a
  # fresh executor and therefore reads the project's CURRENT settings (not a
  # run-start snapshot): changing the project's model between a crash and a
  # resume deliberately applies to the remaining phases.
  defp latch_project_settings(task) when is_map(task) do
    case Map.get(task, :project_id) || Map.get(task, "project_id") do
      id when is_binary(id) and id != "" -> ProjectionStore.project_settings(id)
      _ -> nil
    end
  end

  defp project_setting(state, key) do
    case Map.get(state, :project_settings) do
      %ForemanServer.ProjectSettings{} = settings -> Map.fetch!(settings, key)
      nil -> nil
    end
  end

  defp maybe_put_foreman_model(env, model)
       when is_map(env) and is_binary(model) and model != "" do
    Map.put(env, "FOREMAN_MODEL", model)
  end

  defp maybe_put_foreman_model(env, _model) when is_map(env) do
    env
  end

  defp put_plan_env(env, state, worktree_record) do
    env
    |> Map.merge(plan_subject_env(state))
    |> put_source_prd_path(state, worktree_record)
  end

  defp plan_subject_env(state) do
    # Check plan_context["task"] first (for plan workflows), then fall back to state.task
    # (for all workflows including prd, implement, etc.)
    # Note: state.task uses atom keys from the projection
    plan_task = Map.get(state.plan_context || %{}, "task") || %{}
    fallback_task = state.task || %{}

    Enum.reduce(
      [{"FOREMAN_TASK_TITLE", :title}, {"FOREMAN_TASK_DESCRIPTION", :description}],
      %{},
      fn {var, key}, acc ->
        value =
          Map.get(plan_task, key) || Map.get(plan_task, to_string(key)) ||
            Map.get(fallback_task, key) || Map.get(fallback_task, to_string(key))

        case value do
          v when is_binary(v) and v != "" -> Map.put(acc, var, v)
          _ -> acc
        end
      end
    )
  end

  defp put_source_prd_path(env, state, worktree_record) do
    planning = Map.get(state.plan_context || %{}, "planning") || %{}

    path =
      case Map.get(planning, "prd_path") do
        p when is_binary(p) and p != "" -> p
        _ -> discover_prd_path(state, worktree_record)
      end

    case path do
      p when is_binary(p) and p != "" ->
        Map.put(env, "FOREMAN_SOURCE_PRD_PATH", resolve_phase_path(p, state, worktree_record))

      _ ->
        env
    end
  end

  # For prd workflows, discover PRD from worktree if a prior phase completed
  defp discover_prd_path(state, worktree_record) do
    if state.completed != [] do
      working_directory = working_directory_for(state, worktree_record)

      # Use git to find the most recently added PRD file
      case System.cmd(
             "git",
             [
               "-C",
               working_directory,
               "log",
               "--diff-filter=A",
               "--name-only",
               "-1",
               "--pretty=format:",
               "HEAD",
               "--",
               "docs/PRD/*.md"
             ],
             stderr_to_stdout: true
           ) do
        {output, 0} when output != "" ->
          # output is the file path, e.g. "docs/PRD/PRD-2026-xxx.md"
          # Extract just the relative path
          case String.split(String.trim(output), "\n") do
            [path | _] when is_binary(path) and path != "" ->
              Logger.debug("discover_prd_path: found PRD at #{path}")
              path

            _ ->
              Logger.debug(
                "discover_prd_path: no PRD found in git log output: #{inspect(output)}"
              )

              nil
          end

        _ ->
          Logger.debug("discover_prd_path: git log failed or no PRD found")
          nil
      end
    else
      nil
    end
  end

  defp maybe_put_shell_session_env(env, state) do
    case ensure_shell_session_id(state) do
      {:ok, session_id} when is_binary(session_id) and session_id != "" ->
        Map.put(env, "FOREMAN_SHELL_SESSION_ID", session_id)

      _ ->
        env
    end
  end

  # The branch the run's work was cut from. `FOREMAN_SOURCE_REVISION` cannot
  # serve this role: it is the phase's own `base_ref`, refreshed to the shared
  # checkout's HEAD at each phase start, so diffing against it on a later phase
  # returns nothing. Absent when no phase has started yet (AGENTS.md 5.4b: never
  # insert nil for an absent key) — the review prompts STOP rather than
  # reviewing the wrong range.
  defp maybe_put_base_branch_env(env, state) do
    case run_base_branch(state) do
      {:ok, branch} -> Map.put(env, "FOREMAN_BASE_BRANCH", branch)
      {:error, _reason} -> env
    end
  end

  # Per TRD Decision 10, `TRD_SCOPE` is exported alongside `BEADS_DB`. The
  # value is computed at provisioning by `create_phase_worktree/4` and
  # stamped on the worktree record; see `compute_trd_scope/2` for the
  # derivation.

  defp beads_db_path(plan_context) do
    Map.get(plan_context, "beads_database_path") ||
      Map.get(plan_context, :beads_database_path)
  end

  defp task_id(state) do
    Map.get(state.task, :task_id) || Map.get(state.task, "task_id") ||
      Map.get(state.task, :id) || Map.get(state.task, "id") || ""
  end

  # Canonical task-identity lookup shared by the worktree path (which prefers
  # the provider's external_id) and provider dispatch (claim/complete/fail),
  # so the two can no longer name a different task for the same run
  # (CodeRabbit review). Each field is checked in both key forms; an empty
  # string is truthy in Elixir, so the naive `||` chain this used to be would
  # short-circuit on e.g. `external_id: ""` and never try the next field,
  # falling straight to the caller's fallback even though a valid candidate
  # existed elsewhere (same truthiness class as AGENTS.md 5.4b's
  # `dependencies: false` bug). A field present but not a binary at all is
  # corrupt data, not a reason to try the next field — raise rather than
  # silently skip past it into a plausible-looking fallback (AGENTS.md 5.2;
  # CodeRabbit review).
  defp task_identity_field(task, field) do
    atom_value = Map.get(task, field)
    string_value = Map.get(task, Atom.to_string(field))

    cond do
      is_binary(atom_value) and atom_value != "" -> {:found, atom_value}
      is_binary(string_value) and string_value != "" -> {:found, string_value}
      atom_value not in [nil, ""] -> {:malformed, atom_value}
      string_value not in [nil, ""] -> {:malformed, string_value}
      true -> :absent
    end
  end

  defp task_identity(task) do
    Enum.find_value([:external_id, :task_id, :id], fn field ->
      case task_identity_field(task, field) do
        {:found, value} ->
          {:found, value}

        {:malformed, value} ->
          raise ArgumentError,
                "task.#{field} is present but not a usable identifier: #{inspect(value)}"

        :absent ->
          nil
      end
    end)
  end

  defp worktree_task_id(state) do
    case task_identity(state.task) do
      {:found, id} -> id
      nil -> state.run_id
    end
  end

  defp ensure_shell_session_id(%{run_id: run_id}) do
    case Process.get({__MODULE__, :shell_session_id, run_id}) do
      session_id when is_binary(session_id) and session_id != "" ->
        {:ok, session_id}

      _ ->
        case ForemanServer.Agents.JidoShellRunner.start_session("run-executor", owner: self()) do
          {:ok, session_id} ->
            Process.put({__MODULE__, :shell_session_id, run_id}, session_id)
            {:ok, session_id}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp maybe_stop_shell_session(%{run_id: run_id}) do
    _ = unbind_vfs(run_id)

    case Process.delete({__MODULE__, :shell_session_id, run_id}) do
      session_id when is_binary(session_id) and session_id != "" ->
        _ = ForemanServer.Agents.JidoShellRunner.stop_session(session_id)
        :ok

      _ ->
        :ok
    end
  end

  defp maybe_stop_shell_session(_state), do: :ok

  # TRD-2026-4212be7e JSH-T003 / TRD-034 — VFS isolation per worktree.
  # Bind `run_id` to its worktree root so the shell session rejects
  # commands outside the worktree. Use `bind_with_check` so the
  # configured allowlist (`config :foreman_server, :jido_vfs`) is
  # enforced; if the worktree is outside the allowlist we log and
  # continue without binding (fail-open at the env layer — the shell
  # session itself still enforces isolation via JidoShellRunner's
  # in-memory VFS mount).
  defp bind_vfs(run_id, worktree_path) when is_binary(worktree_path),
    do: bind_vfs(run_id, [worktree_path])

  # All of a run's worktree roots are bound in ONE call: a re-bind replaces the
  # previous binding, so binding repositories one by one would leave only the
  # last.
  defp bind_vfs(run_id, roots)
       when is_binary(run_id) and run_id != "" and is_list(roots) and roots != [] do
    case Process.whereis(VfsIsolation) do
      nil ->
        _ =
          Logger.debug("RunExecutor #{run_id}: VfsIsolation GenServer not running; skipping bind")

        :ok

      _pid ->
        case VfsIsolation.bind_with_check(run_id, roots) do
          :ok ->
            :ok

          {:error, :worktree_not_in_allowed_list} ->
            Logger.warning(
              "RunExecutor #{run_id}: VFS bind refused for #{Enum.join(roots, ",")} (outside allowlist)"
            )

            :ok
        end
    end
  end

  defp bind_vfs(_run_id, _roots), do: :ok

  # The run's repositories as `[{repo_id, record}]`, primary first, then the
  # others in id order. `state.run_worktrees` is the registry (primary
  # included); it is rebuilt from the worktree projection when the state has
  # not been refreshed, so a repository attached mid-run shows up at the
  # next phase.
  defp run_repo_records(state, primary_record) do
    state = with_run_worktrees(state, primary_record)
    primary_id = primary_repo_id(state)
    secondaries = secondary_run_worktrees(state)
    [{primary_id, primary_record} | Enum.map(secondaries, &{&1.repo_id, &1})]
  end

  defp with_run_worktrees(state, nil), do: state

  defp with_run_worktrees(state, primary_record) do
    state |> Map.put(:run_worktree, primary_record) |> load_run_worktrees()
  end

  # Env + prompt view of one repository. `base_branch` is the run's recorded
  # base branch (primary) or the per-repository one from the run projection.
  defp repo_entries(state, primary_record) do
    records = run_repo_records(state, primary_record)
    primary_id = primary_repo_id(state)

    repo_base_branches =
      case ProjectionStore.run(state.run_id) do
        %{repo_base_branches: %{} = map} -> map
        _ -> %{}
      end

    for {repo_id, record} <- records do
      base_branch =
        if repo_id == primary_id do
          case run_base_branch(state) do
            {:ok, branch} -> branch
            _ -> nil
          end
        else
          Map.get(record, :base_branch) || Map.get(repo_base_branches, repo_id)
        end

      %{
        id: repo_id,
        path: record.worktree_path,
        branch: record.branch,
        base_ref: record.base_ref,
        base_branch: base_branch,
        primary: repo_id == primary_id
      }
    end
  end

  # `FOREMAN_PRIMARY_REPO`, `FOREMAN_REPOS` (compact JSON, keys sorted at both
  # levels) and one `FOREMAN_REPO_<ID>_WORKTREE` per repository, the primary
  # included. Emitted whenever the phase has a worktree, single-repository runs
  # too. The primary-only vars (`FOREMAN_WORKTREE_PATH`, ...) keep their
  # meaning; `FOREMAN_*` can never be overridden by project `config.env`
  # (`ProjectEnvironment` refuses the reserved prefix and the executor merges
  # these last). Also binds every root for VFS isolation, once.
  defp put_repo_env(env, state, primary_record) do
    entries = repo_entries(state, primary_record)
    _ = bind_vfs(state.run_id, Enum.map(entries, & &1.path))

    repos =
      entries
      |> Enum.sort_by(& &1.id)
      |> Enum.map(fn entry ->
        {entry.id,
         Jason.OrderedObject.new(
           base_branch: entry.base_branch,
           base_ref: entry.base_ref,
           branch: entry.branch,
           path: entry.path,
           primary: entry.primary
         )}
      end)

    worktree_vars =
      Map.new(entries, fn entry ->
        {"FOREMAN_REPO_#{String.upcase(String.replace(entry.id, "-", "_"))}_WORKTREE", entry.path}
      end)

    env
    |> Map.merge(worktree_vars)
    |> Map.put("FOREMAN_PRIMARY_REPO", primary_repo_id(state))
    |> Map.put("FOREMAN_REPOS", Jason.encode!(Jason.OrderedObject.new(repos)))
  end

  # `add_dirs` for the agent: every NON-primary worktree (the primary is the
  # agent's cwd). Only for a provider whose adapter declares `add_dirs` as a
  # normalized option - `Jido.Harness.RequestResolver` rejects the whole
  # request for the others (e.g. `pi`). Omitted when there is nothing to add,
  # so single-repository runs are unchanged.
  defp maybe_put_add_dirs(driver_opts, state, provider) do
    case secondary_run_worktrees(state) do
      [] ->
        driver_opts

      secondaries ->
        if add_dirs_supported?(provider),
          do: Keyword.put(driver_opts, :add_dirs, Enum.map(secondaries, & &1.worktree_path)),
          else: driver_opts
    end
  end

  defp add_dirs_supported?(provider) when is_atom(provider) do
    case Jido.Harness.Registry.spec(provider) do
      {:ok, %{normalized_options: options}} -> :add_dirs in options
      _ -> false
    end
  end

  defp add_dirs_supported?(_provider), do: false

  @doc false
  def __maybe_put_add_dirs_for_test__(driver_opts, state, provider),
    do: maybe_put_add_dirs(driver_opts, state, provider)

  # Symmetric to `bind_vfs/2`. Idempotent — calling `unbind/1` on an
  # unbound run_id is a no-op in VfsIsolation. Failures from the
  # GenServer (e.g. noproc during shutdown) are swallowed because
  # unbinding is best-effort cleanup.
  defp unbind_vfs(run_id) when is_binary(run_id) and run_id != "" do
    case Process.whereis(VfsIsolation) do
      nil -> :ok
      _pid -> _ = VfsIsolation.unbind(run_id)
    end

    :ok
  end

  defp unbind_vfs(_run_id), do: :ok

  # Test-only exports. Avoid calling these from production code.
  @doc false
  def __bind_vfs_for_test__(run_id, worktree_path), do: bind_vfs(run_id, worktree_path)

  @doc false
  def __unbind_vfs_for_test__(run_id), do: unbind_vfs(run_id)

  # `phase_lineage_base_ref/2` and its export are gone: with one worktree per
  # run there is no predecessor branch to chain a base from. `reuse_run_worktree/2`
  # supplies the per-phase base from the shared checkout's HEAD instead.
  @doc false
  def __reuse_run_worktree_for_test__(record, path), do: reuse_run_worktree(record, path)

  @doc false
  def __commit_phase_worktree_for_test__(state, phase_spec, record),
    do: commit_phase_worktree(state, phase_spec, 1, record)

  @doc false
  def __worktree_cleanup_for_test__(worktree), do: worktree_cleanup(worktree)

  @doc false
  def __cleanup_run_worktree_for_test__(state, outcome), do: cleanup_run_worktree(state, outcome)

  @doc false
  def __warn_uncommitted_work_for_test__(state), do: warn_uncommitted_work(state)

  @doc false
  def __remember_run_base_branch_for_test__(state), do: remember_run_base_branch(state)

  @doc false
  def __finalize_repo_prs_for_test__(state), do: finalize_repo_prs(state)

  @doc false
  def __publish_followup_for_test__(state), do: publish_followup(state)

  @doc false
  def __finalize_repo_prs_and_cleanup_for_test__(state), do: finalize_repo_prs_and_cleanup(state)

  @doc false
  def __signal_pr_ready_for_test__(state, pr_url), do: signal_pr_ready(state, pr_url)

  @doc false
  def __maybe_auto_pr_for_test__(state), do: maybe_auto_pr(state)

  @doc false
  def __handle_phase_body_error_for_test__(
        state,
        phase_spec,
        phase_index,
        worktree_record,
        reason
      ) do
    handle_phase_body_error(
      state,
      phase_spec,
      phase_index,
      worktree_record,
      reason,
      {:error, reason}
    )
  end

  @doc false
  def __run_phases_for_test__(state), do: run_phases(state)

  @doc false
  def __finish_phases_for_test__(state), do: finish_phases(state)

  @doc false
  def __run_base_branch_for_test__(state), do: run_base_branch(state)

  @doc false
  def __auto_pr_context_for_test__(state, base_branch), do: auto_pr_context(state, base_branch)

  @doc false
  def __find_resumable_worktree_for_test__(run_id), do: find_resumable_worktree(run_id)
  @doc false
  def __prepare_agent_launch_for_test__(state, phase_spec, index, phase_index, worktree_record),
    do: prepare_agent_launch(state, phase_spec, index, phase_index, worktree_record)

  @doc false
  def __preflight_for_test__(state), do: preflight_providers_and_models(state)

  @doc false
  def __latch_project_settings_for_test__(task), do: latch_project_settings(task)

  @doc false
  def __foreman_env_for_test__(state, worktree_record, artifact_path, model),
    do: foreman_env(state, worktree_record, artifact_path, model)

  def __command_phase_inbox_progress_covered_for_test__(state, phase_spec),
    do: command_phase_inbox_progress_covered?(state, PhaseSpec.normalize(phase_spec))

  def __command_phase_inbox_progress_system_prompt_for_test__,
    do: command_phase_inbox_progress_system_prompt()

  def __append_system_prompt_for_test__(driver_opts, text),
    do: append_system_prompt(driver_opts, text)

  @doc false
  def __maybe_put_command_phase_inbox_system_prompt_for_test__(driver_opts, state, phase_spec),
    do:
      maybe_put_command_phase_inbox_system_prompt(
        driver_opts,
        state,
        PhaseSpec.normalize(phase_spec)
      )

  @doc false
  def __render_command_template_for_test__(command, state, phase_spec, index, context_bundle),
    do:
      render_command_template(
        command,
        state,
        PhaseSpec.normalize(phase_spec),
        index,
        context_bundle
      )

  @doc false
  def __worktree_task_id_for_test__(task, run_id),
    do: worktree_task_id(%{task: task, run_id: run_id})

  @doc false
  def __provider_task_id_for_test__(task, run_id),
    do: provider_task_id(%{task: task, run_id: run_id})

  @doc false
  def __fetch_project_id_for_test__(task), do: fetch_project_id(%{task: task})

  @doc false
  def __assert_safe_path_identifier_for_test__(identifier),
    do: assert_safe_path_identifier(identifier)

  @doc false
  def __create_run_worktree_for_test__(state, phase_index),
    do: create_run_worktree(state, phase_index)

  @doc false
  def __resolve_provisioned_base_for_test__(state, spec),
    do: resolve_provisioned_base(state, spec)

  @doc false
  def __rehydrate_resume_context_for_test__(state), do: rehydrate_resume_context(state)

  @doc false
  def __resume_prelude_for_test__(state), do: resume_prelude(state)

  # Runs `handle_kickoff_ready/1` (resume prelude, then the first phase on
  # success) as the GenServer callback result; it skips only the provider and
  # model preflight that precedes it in `kickoff_preflight/1`.
  @doc false
  def __handle_kickoff_ready_for_test__(state), do: handle_kickoff_ready(state)

  @doc false
  def __resolve_run_repo_set_for_test__(state), do: resolve_run_repo_set(state)

  @doc false
  def __run_sandbox_for_test__(state), do: run_sandbox(state)

  @doc false
  def __load_run_worktrees_for_test__(state), do: load_run_worktrees(state)

  @doc false
  def __commit_secondary_worktrees_for_test__(state, phase_spec, phase_index),
    do: commit_secondary_worktrees(state, phase_spec, phase_index)

  @doc false
  def __ensure_run_worktree_for_test__(state, phase_index),
    do: ensure_run_worktree(state, phase_index)

  @doc false
  def __maybe_create_worktree_for_test__(state, phase_index),
    do: maybe_create_worktree(state, phase_index)

  # Provider-facing identifier for the task. Shares `task_identity/1` with
  # `worktree_task_id/1` (CodeRabbit review) so the worktree and the
  # provider dispatch (claim/complete/fail) can never disagree about which
  # task a run belongs to. Falls back to `task_id/1` — not `state.run_id` —
  # for tasks that were never linked to a provider issue (e.g. tests that
  # bypass the import path).
  defp provider_task_id(state) do
    case task_identity(state.task) do
      {:found, id} -> id
      nil -> task_id(state)
    end
  end

  # Phase specs are normalized to canonical atom keys by
  # `PhaseSpec.normalize/1` at `extract_phase_specs/1`, the single funnel
  # through which every spec enters the executor. That absorbs both inbound
  # shapes — the hybrid map `Catalog.resolve_workflow/3` builds in memory and
  # the fully string-keyed one that comes back when the `TaskApproved`
  # snapshot is JSON-decoded on replay — so reads here are plain atom
  # lookups. `phase_value/2` remains as the single named read point.
  defp phase_value(phase_spec, key) when is_atom(key) do
    Map.get(phase_spec, key)
  end

  # `:action` is derived by `PhaseSpec.normalize/1` from the command/bash
  # fields, so it is always one of `:command`, `:bash`, `:prompt` — never a
  # JSON-round-tripped binary. The former "command"/"bash" string remap here
  # was compensation for the un-normalized shape and would now mask a
  # normalizer defect rather than tolerate a legitimate input.
  defp phase_action(phase_spec) do
    phase_value(phase_spec, :action)
  end

  defp phase_spec_name(phase_spec) do
    Map.get(phase_spec, :name) || ""
  end

  defp phase_timeout_opts(phase_spec) do
    case Map.get(phase_spec, :timeout_minutes) do
      nil -> []
      0 -> [timeout_ms: :infinity]
      minutes when is_integer(minutes) -> [timeout_ms: minutes * 60_000]
    end
  end

  @doc false
  def phase_number(phase_spec, index), do: PhaseSpec.number(phase_spec, index)

  @doc """
  Directory under which runs write their default artifacts (`~/.foreman/runs`). The phase report
  archive (`ForemanServer.RunArtifacts.archive_path/3`) lives under the same root, in
  `<run_id>/archive/`.
  """
  @spec artifact_base() :: String.t()
  def artifact_base, do: default_artifact_base()

  defp default_artifact_base do
    case System.fetch_env("HOME") do
      {:ok, home} -> Path.join([home, ".foreman", "runs"])
      _ -> Path.join([File.cwd!(), ".foreman", "runs"])
    end
  end

  # An ad-hoc task carries no tracker record, so provider callbacks must not fire.
  defp provider_tracked?(state) do
    case Map.get(state.task, :provider_tracked, Map.get(state.task, "provider_tracked", true)) do
      false -> false
      _ -> true
    end
  end

  defp maybe_claim_task(state) do
    case provider_tracked?(state) and provider_enabled?(project_id(state)) do
      true ->
        claim(project_id(state), provider_task_id(state), task_provider_actor(), state.run_id)
        |> to_lifecycle_result()

      false ->
        :ok
    end
  end

  defp maybe_complete_task(state) do
    case provider_tracked?(state) and provider_enabled?(project_id(state)) do
      true ->
        case complete(
               project_id(state),
               provider_task_id(state),
               state.run_id,
               completion_artifact_path(state),
               completion_commit_sha(state)
             ) do
          {:ok, :already_terminal} -> :ok
          {:ok, _issue} -> dispatch_task_execution_complete(state)
          {:error, reason} -> {:error, reason}
        end

      false ->
        dispatch_task_execution_complete(state)
    end
  end

  # Attempt 1 of the task provider's `fail` (e.g. Beads `--status blocked`), run by
  # `emit_phase_failure/4` BEFORE `run.fail` (see the dispatch-order comment there).
  # Never raises and never gates the run: whatever happens is returned as a value
  # for `finish_task_failure/3`, so `run.fail` is dispatched either way.
  @typep provider_fail_attempt ::
           :untracked
           | :provider_failed
           | {:retry, map()}
           | {:permanent, term()}

  @spec attempt_task_fail(state(), map(), non_neg_integer(), FailureCause.t() | term()) ::
          provider_fail_attempt()
  defp attempt_task_fail(state, phase_spec, index, reason) do
    case provider_tracked?(state) and provider_enabled?(project_id(state)) do
      true ->
        failure_reason =
          merge_failure_reason(reason, %{
            artifact_path: ArtifactTemplate.path(state, phase_spec, index)
          })

        try do
          case TaskProviderEffect.run(
                 state.run_id,
                 project_id(state),
                 :fail,
                 provider_task_id(state),
                 fn ->
                   fail(project_id(state), provider_task_id(state), state.run_id, failure_reason)
                 end
               ) do
            {:ok, _issue} ->
              :provider_failed

            {:error, {kind, _detail} = refusal}
            when kind in [
                   :effect_unresolved,
                   :effect_undecided,
                   :effect_check_failed,
                   :effect_marker_malformed,
                   :intent_not_recorded
                 ] ->
              # `Effect.run/4` refused: the provider was never called.
              {:permanent, {:provider_fail_not_attempted, refusal}}

            {:error, error_reason} ->
              case classify_fail_reason(error_reason) do
                :permanent -> {:permanent, error_reason}
                :transient -> {:retry, failure_reason}
              end
          end
        rescue
          exception -> {:permanent, {:provider_fail_raised, Exception.message(exception)}}
        catch
          :exit, exit_reason -> {:permanent, {:provider_fail_exited, exit_reason}}
        end

      false ->
        :untracked
    end
  end

  # A follow-up run has no task: there is no `task:` stream to move, so nothing is dispatched.
  defp dispatch_task_execution_complete(state) do
    if task_id(state) == "", do: :ok, else: do_dispatch_task_execution_complete(state)
  end

  defp do_dispatch_task_execution_complete(state) do
    dispatch_system_command(
      "task.execution_complete",
      Identity.task_complete_command_id(state.run_id),
      "task:#{task_id(state)}",
      %{task_id: task_id(state), run_id: state.run_id}
    )
    |> to_dispatch_result()
  end

  defp dispatch_task_execution_fail(state, reason) do
    if task_id(state) == "",
      do: :ok,
      else: do_dispatch_task_execution_fail(state, reason)
  end

  defp do_dispatch_task_execution_fail(state, reason) do
    dispatch_system_command(
      "task.execution_fail",
      Identity.task_fail_command_id(state.run_id),
      "task:#{task_id(state)}",
      %{task_id: task_id(state), run_id: state.run_id, reason: FailureCause.render(reason)}
    )
    |> to_dispatch_result()
  end

  defp dispatch_run_complete(state) do
    # Sequence is intentionally omitted — the Run aggregate normalizes a
    # nil/missing sequence against its in-memory `last_sequence`, so the
    # executor does not need to know the next expected version.
    dispatch_system_command(
      "run.complete",
      Identity.run_complete_command_id(state.run_id),
      "run:#{state.run_id}",
      %{run_id: state.run_id}
    )
  end

  defp dispatch_run_fail(state, reason) do
    case consume_dispatch_injection(:run_fail) do
      {:error, _} = err ->
        err

      :passthrough ->
        dispatch_system_command(
          "run.fail",
          Identity.run_fail_command_id(state.run_id),
          "run:#{state.run_id}",
          %{run_id: state.run_id, reason: FailureCause.render(reason)}
        )
        |> to_dispatch_result()
    end
  end

  # -- run.fail retry helper ----------------------------------------------
  #
  # The `run.fail` dispatch is the load-bearing terminal invariant: a
  # non-terminal run blocks `task.retry`, holds `worker_status` in a
  # blocked state, and prevents downstream consumers (projection,
  # BootReconciliation) from reconciling the task. When `run.fail`
  # itself fails (transport, dispatcher down, aggregate reject) the
  # executor MUST NOT silently `:stop, :normal` — that path drops the
  # reason on the floor and leaves the run non-terminal until the
  # StuckDetector's 15-min idle threshold fires.
  #
  # This helper implements a fast bounded retry followed by an indefinite
  # slow retry, except for a `{:not_found, :run, _}` rejection, which gets a
  # ceiling (`@max_not_found_dispatch_attempts`, below):
  #
  #   * Fast budget: up to `@max_terminal_dispatch_attempts` attempts with
  #     exponential backoff capped at `@terminal_dispatch_backoff_cap_ms`
  #     (a few seconds total). This covers transient dispatcher blips
  #     without holding the run open longer than the original timeout.
  #   * Slow loop: on fast-budget exhaustion, schedule another attempt
  #     every `@terminal_dispatch_slow_interval_ms`. The executor STAYS
  #     ALIVE — no abnormal exit, no supervisor restart, no impact on
  #     other runs. The slow loop terminates when either `run.fail`
  #     finally succeeds, or the run is already terminal via a parallel
  #     safety net (StuckDetector's `run.flag_stuck` at 15-min idle
  #     makes our next `run.fail` return `{:error, :run_terminal}`,
  #     which we treat as success and stop normally).
  #
  # This design deliberately avoids exiting `:abnormal` because the
  # supervisor's `max_restarts/max_seconds` budget is shared across every
  # active run; a single dispatch loop in one run could exhaust the
  # budget and drop every other executor. Keeping the executor alive
  # during the slow loop isolates the impact to the affected run only.
  @max_terminal_dispatch_attempts 5
  @terminal_dispatch_backoff_base_ms 250
  @terminal_dispatch_backoff_cap_ms 2_000
  @terminal_dispatch_slow_interval_ms 60_000

  # `{:not_found, :run, _}` means the run aggregate does not exist
  # (`ForemanServer.Aggregates.Run.require_exists/2`). Waiting cannot create it, so this
  # rejection gets a small ceiling instead of the unbounded slow loop. Every other
  # error keeps the fast-then-slow behaviour described above.
  @max_not_found_dispatch_attempts 3

  # Returns `:ok` when the executor may stop normally, or `:retry` when
  # the helper has scheduled another attempt and the executor must stay
  # alive (`{:noreply, ...}`).
  defp finalize_terminal_dispatch(state, reason) do
    finalize_terminal_dispatch(state, reason, :fast, 1)
  end

  defp finalize_terminal_dispatch(state, reason, attempt_kind, attempt) do
    case dispatch_run_fail(state, reason) do
      :ok ->
        Logger.info(
          "RunExecutor #{state.run_id} terminal dispatch succeeded (#{attempt_kind} attempt #{attempt})"
        )

        :ok

      {:error, {:run_terminal, _status}} ->
        Logger.info(
          "RunExecutor #{state.run_id} terminal dispatch: run already terminal " <>
            "(#{attempt_kind} attempt #{attempt})"
        )

        :ok

      {:error, {:not_found, :run, _id}} when attempt >= @max_not_found_dispatch_attempts ->
        # No aggregate, so there is no stream to write `RunFailed` to: there is no terminal
        # event to emit here. Ending the loop and releasing the slot IS the outcome.
        Logger.error(
          "RunExecutor #{state.run_id} terminal dispatch #{attempt_kind} attempt #{attempt} " <>
            "gave up: the run aggregate does not exist, so run.fail can never be accepted; " <>
            "releasing the run slot and stopping"
        )

        release_run_slot(state, "run_aggregate_not_found")
        :ok

      {:error, dispatch_reason} ->
        {backoff_ms, next_kind} = next_terminal_dispatch_step(attempt_kind, attempt)

        Logger.warning(
          "RunExecutor #{state.run_id} terminal dispatch #{attempt_kind} attempt #{attempt} " <>
            "failed: #{inspect(dispatch_reason)}; retrying in #{backoff_ms}ms as #{next_kind}"
        )

        Process.send_after(
          self(),
          {:retry_terminal_dispatch, reason, next_kind, attempt + 1},
          backoff_ms
        )

        :retry
    end
  end

  defp next_terminal_dispatch_step(:fast, attempt)
       when attempt >= @max_terminal_dispatch_attempts do
    {@terminal_dispatch_slow_interval_ms, :slow}
  end

  defp next_terminal_dispatch_step(:fast, attempt) do
    backoff_ms =
      @terminal_dispatch_backoff_base_ms
      |> Kernel.*(:math.pow(2, attempt - 1))
      |> min(@terminal_dispatch_backoff_cap_ms)
      |> trunc()

    {backoff_ms, :fast}
  end

  defp next_terminal_dispatch_step(:slow, _attempt) do
    {@terminal_dispatch_slow_interval_ms, :slow}
  end

  # `RunFailed` is what makes the Dispatcher release a run's slot (`terminate_slot/2`), and a
  # run whose aggregate does not exist can never be failed, so the executor releases the slot
  # itself, through the ONE release builder (`RunSlots.release_command/3`, TRD-002); releasing a
  # run that holds no slot is a no-op. A `GenServer.call` exit (the slot actor died or is not
  # registered) must not crash the executor: an abnormal exit restarts it and spends the
  # supervisor restart budget every run shares. A release that fails is logged and the executor
  # still stops; the slot then stays held until something releases it, and the
  # `RunLifecycleReconciler` backstop sweep does not while the run's task is `in_progress`
  # (`admission_in_flight?/1`).
  defp release_run_slot(state, reason) do
    case project_id(state) do
      project_id when is_binary(project_id) and project_id != "" ->
        case CommandGateway.dispatch_system(
               RunSlots.release_command(project_id, state.run_id, reason)
             ) do
          {:ok, _} ->
            :ok

          {:error, release_reason} ->
            Logger.error(
              "RunExecutor #{state.run_id} run_slots.release (#{reason}) failed: " <>
                "#{inspect(release_reason)}; the run slot stays held"
            )

            :ok
        end

      _ ->
        Logger.error(
          "RunExecutor #{state.run_id} cannot resolve a project id; run_slots.release " <>
            "(#{reason}) skipped, the run slot stays held"
        )

        :ok
    end
  catch
    :exit, exit_reason ->
      Logger.error(
        "RunExecutor #{state.run_id} run_slots.release (#{reason}) exited: " <>
          "#{inspect(exit_reason)}; the run slot stays held"
      )

      :ok
  end

  # Centralizes the `:stop, :normal` after a `run.fail` dispatch so the
  # five silent-stop paths in this module cannot drop a reason on the floor.
  defp finalize_terminal_and_stop(state, reason) do
    # `cleanup: always` means always, including the failure path. `on_success`
    # deliberately retains the checkout here so a failed run can be inspected;
    # that distinction is the whole reason `on_success` is not a synonym for
    # `always`.
    _ = cleanup_run_worktree(state, :failure)

    case finalize_terminal_dispatch(state, reason) do
      :ok -> {:stop, :normal, %{state | status: :failed}}
      :retry -> {:noreply, %{state | status: :failed}}
    end
  end

  # Test seam: a counter-driven function that decides whether to inject
  # a `{:error, reason}` into the next `run.fail` dispatch. Production
  # code reads the env at every call so a test can set the hook
  # immediately before the run starts and clear it (or let it fall
  # through to `:passthrough`) on the second attempt.
  #
  # Function shape: `(attempt_count) -> :passthrough | {:error, reason}`.
  defp consume_dispatch_injection(:run_fail) do
    case Application.get_env(:foreman_server, :run_executor_test_dispatch_failure) do
      nil ->
        :passthrough

      fun when is_function(fun, 1) ->
        count = bump_dispatch_injection_count()
        fun.(count)

      _ ->
        :passthrough
    end
  end

  defp bump_dispatch_injection_count do
    current = Application.get_env(:foreman_server, :run_executor_test_dispatch_attempt_count, 0)
    next = current + 1
    Application.put_env(:foreman_server, :run_executor_test_dispatch_attempt_count, next)
    next
  end

  defp resolve_provider(project_id, transition, run_id) do
    with {:ok, project} <- fetch_project_projection(project_id),
         {:ok, task_provider} <- fetch_task_provider(project),
         {:ok, project_config} <- fetch_project_config(task_provider),
         {:ok, %{provider_module: registered_module}} <-
           TaskProviderRegistry.project_config(project_id),
         {:ok, binding} <- fetch_storage_binding(registered_module, project_config),
         {:ok, provider_module} <-
           TaskProviderRegistry.route(transition, {project_id, binding}) do
      project_config =
        if run_id && run_id != "",
          do: Map.put(project_config, :run_id, run_id),
          else: project_config

      {:ok, provider_module, project_config}
    end
  end

  defp fetch_project_projection(project_id) do
    case ProjectionStore.project_projection(project_id) do
      %{} = project -> {:ok, project}
      _ -> {:error, :project_not_found}
    end
  end

  defp fetch_task_provider(project) do
    task_provider =
      Map.get(project, :task_provider) ||
        Map.get(project, "task_provider") ||
        get_in(project, [:config, :task_provider]) ||
        get_in(project, [:config, "task_provider"])

    if is_map(task_provider),
      do: {:ok, task_provider},
      else: {:error, :task_provider_not_configured}
  end

  defp fetch_project_config(task_provider) do
    project_config = Map.get(task_provider, :config) || Map.get(task_provider, "config")

    if is_map(project_config),
      do: {:ok, project_config},
      else: {:error, :task_provider_not_configured}
  end

  # The project's binding to its provider's storage: the config key the provider's declared storage
  # scheme names (`database_path` for `:sqlite`, `cwd` for `:cli_process`).
  defp fetch_storage_binding(provider_module, project_config) do
    case StorageBinding.fetch(provider_module, project_config) do
      {:ok, binding} -> {:ok, binding}
      {:error, _reason} -> {:error, :task_provider_not_configured}
    end
  end

  defp provider_enabled?(project_id) when is_binary(project_id) and project_id != "" do
    case fetch_project_projection(project_id) do
      {:ok, project} -> match?({:ok, _}, fetch_task_provider(project))
      {:error, _reason} -> false
    end
  end

  defp provider_enabled?(_project_id), do: false

  defp completion_artifact_path(state) do
    index =
      cond do
        is_integer(state.current_phase) ->
          state.current_phase

        state.phase_specs == [] ->
          nil

        true ->
          length(state.phase_specs) - 1
      end

    case index do
      idx when is_integer(idx) and idx >= 0 ->
        phase_spec = Enum.at(state.phase_specs, idx) || %{}
        ArtifactTemplate.path(state, phase_spec, phase_number(phase_spec, idx))

      _ ->
        nil
    end
  end

  # The one commit a completion may name as evidence: the newest commit the run itself made on its
  # branch, the head of `base_ref..HEAD` in the run's worktree. `base_ref` is the commit the
  # worktree was cut from, so a run that made no commit has an empty list and NO sha: HEAD is then
  # the base, a commit that predates the run, and naming it would be a false completion claim. That
  # covers a clean tree after every phase and a run whose phases all declare `commit: false`.
  # Commits the agent made itself count along with Foreman's phase commits, so a phase whose
  # commit step reports `:nothing_to_commit` still yields one. `finalize_run/1` reaches the close
  # only after `finish_phases/1`, so every phase's commit step has already run by now.
  defp completion_commit_sha(state) do
    case Map.get(state, :run_worktree) do
      nil ->
        nil

      %{worktree_path: path, base_ref: base_ref} when is_binary(path) and is_binary(base_ref) ->
        case JobsiteGit.commits_between(path, base_ref, "HEAD") do
          # `git log` lists the head first.
          {:ok, [%{sha: sha} | _older]} ->
            sha

          {:ok, []} ->
            nil

          {:error, %JobsiteError{} = error} ->
            Logger.warning(
              "RunExecutor #{state.run_id} could not list the commits its run made in #{path}, " <>
                "so its completion names none: #{inspect(error)}"
            )

            nil
        end
    end
  end

  defp build_failure_token(run_id, reason) do
    failure_reason = normalize_failure_reason(reason)

    artifact_path =
      Map.get(failure_reason, :artifact_path) || Map.get(failure_reason, "artifact_path")

    transition_comment =
      case normalized_transition_comment(
             Map.get(failure_reason, :transition_comment) ||
               Map.get(failure_reason, "transition_comment")
           ) do
        nil -> default_transition_comment(run_id, artifact_path)
        comment -> comment
      end

    failure_reason
    |> Map.put(:run_id, run_id)
    |> Map.put(:artifact_path, artifact_path)
    |> Map.put(:transition_comment, transition_comment)
  end

  defp completion_token(run_id, artifact_path, nil),
    do: %{run_id: run_id, artifact_path: artifact_path}

  defp completion_token(run_id, artifact_path, commit_sha),
    do: %{run_id: run_id, artifact_path: artifact_path, commit_sha: commit_sha}

  defp normalize_failure_reason(%FailureCause{} = reason),
    do: %{reason: FailureCause.render(reason)}

  defp normalize_failure_reason(%{} = reason), do: reason
  defp normalize_failure_reason(reason), do: %{reason: inspect(reason)}

  defp merge_failure_reason(%FailureCause{} = reason, extra),
    do: Map.put(extra, :reason, FailureCause.render(reason))

  defp merge_failure_reason(%{} = reason, extra), do: Map.merge(reason, extra)
  defp merge_failure_reason(reason, extra), do: Map.put(extra, :reason, inspect(reason))

  defp normalized_transition_comment(comment) when is_binary(comment) do
    case String.trim(comment) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalized_transition_comment(_comment), do: nil

  defp default_transition_comment(run_id, artifact_path) do
    "foreman-run:#{run_id}:#{artifact_path}"
  end

  # A claim another actor holds is refused with one of `@claim_refusal_codes`. Foreman refreshes
  # its ready set exactly once: a task that is no longer ready is lost, one that is still ready is
  # claimed once more, and a claim refused again is lost too. Losing a claim fails the run before
  # any phase dispatches, which drops the task from the dispatch set, and records the loss on
  # `[:foreman_server, :task_provider, :claim, :lost]`. There is no third attempt. Any other
  # failure, a failed refresh included, proves nothing about the claim and is returned as it came.
  defp maybe_retry_lost_claim(
         {:error, %ProviderError{code: code} = refusal},
         provider_module,
         project_config,
         task_id,
         actor
       )
       when code in @claim_refusal_codes do
    case provider_module.list_ready(project_config, []) do
      {:ok, issues} when is_list(issues) ->
        if Enum.any?(issues, &issue_matches_task_id?(&1, task_id)) do
          retry_refused_claim(provider_module, project_config, task_id, actor)
        else
          claim_lost(refusal)
        end

      other ->
        Logger.warning(
          "RunExecutor claim #{task_id}: refreshing the ready set after a refused claim " <>
            "did not return a list of issues: #{inspect(other)}"
        )

        {:error, refusal}
    end
  end

  defp maybe_retry_lost_claim(result, _provider_module, _project_config, _task_id, _actor),
    do: result

  defp retry_refused_claim(provider_module, project_config, task_id, actor) do
    case provider_module.claim(task_id, actor, project_config) do
      {:error, %ProviderError{code: code} = refusal} when code in @claim_refusal_codes ->
        claim_lost(refusal)

      result ->
        result
    end
  end

  defp claim_lost(refusal) do
    TaskProviderTelemetry.emit(@claim_lost_event, %{count: 1}, %{})
    {:error, refusal}
  end

  defp issue_matches_task_id?(issue, task_id) when is_map(issue) do
    Map.get(issue, :id) == task_id || Map.get(issue, "id") == task_id
  end

  defp issue_matches_task_id?(_issue, _task_id), do: false

  defp task_provider_actor do
    Application.get_env(:foreman_server, :task_provider, [])
    |> Keyword.get(:actor)
  end

  defp to_lifecycle_result({:ok, _result}), do: :ok
  defp to_lifecycle_result({:error, reason}), do: {:error, reason}
  defp to_dispatch_result({:ok, _result}), do: :ok
  defp to_dispatch_result({:error, reason}), do: {:error, reason}

  defp plan_context_for(task_projection) do
    with {:ok, base} <- fetch_plan_base(task_projection),
         {:ok, enriched} <- merge_implementation_context(base, task_projection) do
      {:ok, enriched}
    else
      {:error, _} = err -> err
    end
  end

  defp fetch_plan_base(task_projection) do
    case ForemanServer.Workflow.PlanContext.build(task_projection) do
      {:ok, ctx} -> {:ok, ctx}
      {:not_applicable, _} -> {:ok, %{}}
      {:error, _} = err -> err
    end
  end

  # The frozen ImplementationContext is computed at task approval by
  # `CommandGateway.freeze_implementation_context/2` and persisted under
  # `workflow_snapshot["implementation"]`. Re-running
  # `ImplementationContext.build/1` at execution time would re-resolve
  # the source revision and could observe a different commit than the
  # one that was approved. We therefore copy the payload verbatim from
  # the snapshot.
  defp merge_implementation_context(base, task_projection) do
    case implementation_payload_from_snapshot(task_projection) do
      nil ->
        {:ok, base}

      payload when is_map(payload) ->
        {:ok, Map.merge(base, stringify_keys(payload))}

      _ ->
        {:ok, base}
    end
  end

  # `enforce_required_file` and downstream phase adapters look up flat
  # `requiredFile: trd_path`-style keys as strings. The frozen
  # implementation payload carried in `workflow_snapshot["implementation"]`
  # arrives with atom keys; normalize to strings at the merge boundary so
  # flat-context gates resolve atomically without forcing every caller
  # to dual-key Map.get. Existing plan-task keys (`planning.prd_path` etc.)
  # already arrive as strings from `PlanContext.build`, so this only
  defp stringify_keys(payload) when is_map(payload) do
    Map.new(payload, fn {k, v} -> {to_string(k), v} end)
  end

  defp implementation_payload_from_snapshot(task_projection) do
    snapshot =
      Map.get(task_projection, :workflow_snapshot) ||
        Map.get(task_projection, "workflow_snapshot") || %{}

    cond do
      is_map(snapshot) and is_map(Map.get(snapshot, "implementation")) ->
        Map.get(snapshot, "implementation")

      is_map(snapshot) and is_map(Map.get(snapshot, :implementation)) ->
        Map.get(snapshot, :implementation)

      true ->
        nil
    end
  end

  defp plan_context_error(state) do
    case Map.get(state.plan_context || %{}, :__plan_context_error__) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  # Post-agent gate. Returns the run state, updated with whatever the phase
  # captured, so a discovered planning document reaches the next phase.
  #
  # Two kinds of gate share the `requiredFile` key:
  #
  #   * A planning document (`planning.prd_path`, `planning.trd_path`) is
  #     DISCOVERED. Foreman does not name the file and does not require the
  #     agent to reproduce a name — that contract failed in three
  #     consecutive live runs. `PlanContext.discover_document/3` asks git
  #     what new document appeared since the phase's base commit, and the
  #     answer is captured into the plan context under the same key.
  #   * Every other key still names a context value that must resolve to an
  #     existing file (the frozen ImplementationContext's `trd_path`, which
  #     Foreman validated at approval and the agent only reads).
  @doc false
  def enforce_required_file(state, phase_spec, phase_index, worktree_record) do
    case Map.get(phase_spec, :required_file) do
      nil ->
        {:ok, state}

      "" ->
        {:error, {:required_file_blank, phase_index}}

      key when is_binary(key) ->
        case PlanContext.document_dir(key) do
          nil -> enforce_context_file(state, key, phase_index, worktree_record)
          docs_dir -> capture_planning_document(state, key, docs_dir, worktree_record)
        end

      _ ->
        {:error, {:required_file_invalid, phase_index}}
    end
  end

  defp enforce_context_file(state, key, phase_index, worktree_record) do
    case resolve_context_key(state, key, phase_index) do
      {:ok, path} ->
        absolute_path = resolve_phase_path(path, state, worktree_record)

        if File.regular?(absolute_path) do
          {:ok, state}
        else
          {:error, {:required_file_missing, key, absolute_path}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The captured path is threaded into the run's own plan context, which is
  # what `context_for/2` and `base_context/4` hand the NEXT phase — so
  # `create-trd` reads the PRD the `create-prd` agent actually wrote rather
  # than one Foreman invented. Discovery failures propagate verbatim; each
  # cause has its own tuple (see `PlanContext.discover_document/3`).
  defp capture_planning_document(state, key, docs_dir, worktree_record) do
    working_directory = working_directory_for(state, worktree_record)
    base_ref = phase_base_ref(worktree_record)

    case PlanContext.discover_document(working_directory, docs_dir, base_ref) do
      {:ok, relative_path} ->
        {:ok,
         %{
           state
           | plan_context:
               PlanContext.capture_document(state.plan_context || %{}, key, relative_path)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The commit the phase's checkout was created at. Discovery needs it
  # because an agent that COMMITS its document leaves nothing in the
  # working tree to scan; `base_ref..HEAD` is where that document is.
  # `Worktree.create/1` pins the worktree to this revision and both
  # `create_phase_worktree/4` and `create_default_worktree/3` carry it back
  # on the record, so no new event is needed. A phase that ran with no
  # worktree has no recorded base: nil travels through to
  # `:planning_document_base_unknown` rather than silently degrading the
  # gate to a working-tree-only scan that cannot see a committed document.
  defp phase_base_ref(%{base_ref: base_ref}) when is_binary(base_ref) and base_ref != "",
    do: base_ref

  defp phase_base_ref(_), do: nil

  # The ONE rule that turns a context path into an absolute one: paths live
  # in the same working directory the agent executed in — the phase worktree
  # when one is active, otherwise the project's working directory. Relative
  # paths resolve against that root so `File.regular?/1` checks the file the
  # agent actually had access to, not the daemon's cwd. Absolute paths (the
  # frozen ImplementationContext can carry one) pass through.
  #
  # A discovered planning document is stored relative for the same reason:
  # git reports it relative to the repository root, and only the consuming
  # phase knows which checkout it is looking at.
  defp resolve_phase_path(path, state, worktree_record) when is_binary(path) do
    if Path.type(path) == :absolute do
      path
    else
      Path.join(working_directory_for(state, worktree_record), path)
    end
  end

  defp resolve_context_key(state, key, phase_index) when is_binary(key) do
    segments = String.split(key, ".", trim: true)

    cond do
      segments == [] -> {:error, {:required_file_blank_key, key}}
      Enum.any?(segments, &(&1 == "")) -> {:error, {:required_file_blank_segment, key}}
      true -> traverse_context_key(context_for(state, phase_index), segments)
    end
  end

  defp context_for(state, phase_index) do
    base = %{
      "phase_id" => Identity.phase_id(state.run_id, phase_index),
      "run_id" => state.run_id,
      "task_id" => task_id(state)
    }

    Map.merge(base, state.plan_context || %{})
  end

  defp traverse_context_key(_ctx, []), do: {:error, :required_file_traversal_failed}

  defp traverse_context_key(ctx, [segment]) when is_map(ctx) do
    case Map.get(ctx, segment) do
      nil -> {:error, {:required_file_unknown_key, segment}}
      path when is_binary(path) -> {:ok, path}
      _ -> {:error, {:required_file_invalid_path, segment}}
    end
  end

  defp traverse_context_key(ctx, [segment | rest]) when is_map(ctx) do
    case Map.get(ctx, segment) do
      %{} = next -> traverse_context_key(next, rest)
      _ -> {:error, {:required_file_unknown_key, segment}}
    end
  end
end
