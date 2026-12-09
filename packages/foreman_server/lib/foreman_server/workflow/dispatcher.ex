defmodule ForemanServer.Workflow.Dispatcher do
  @moduledoc """
  Supervised workflow dispatcher.

  Subscribes to `ProjectionStore` event broadcasts and reacts to:

    * `TaskApproved` — issues a deterministic `task.dispatch` system
      command so the projection store transitions the task from
      `ready` → `dispatching` and the next-event handler eventually
      emits `TaskDispatched`.
    * `TaskDispatched` — enters the run admission flow through
      `RunAdmission.start/2`, which reserves the project slot and appends
      `RunStarted` before handing the run handoff to `RunSupervisor`.

    * `RunCancelled`, `RunFlaggedStuck`, `RunCompleted`, `RunFailed`,
      `RunBlocked` — fans out to `BootReconciliation.run_terminated/3`
      so the orphan-task dispatch path is identical to the boot scan.
      Earlier builds only reacted to `RunCancelled`; the other terminal
      events were silently dropped, leaving tasks bound to dead runs.
      A `RunCancelled` passes `outcome: "cancelled"` with it, so the task
      acknowledgement also settles the task to `failed` and hands the issue
      the run claimed back to the task provider (in `BootReconciliation`,
      never in this process): the executor stops a cancelled run without
      settling its task or its issue.
      `RunBlocked` is also terminal for lease cleanup: a blocked run
      must release its Beads-DB lease so queued peers can be promoted.
    * Any of the terminal run events above also dispatches the matching
      per-DB Beads lease command (`lease.release` for the holder,
      `lease.remove_waiter` for queued waiters). Both commands are
      idempotent no-ops when the run_id is not bound to the lease, so
      the dispatcher can fire them unconditionally once it has the
      lease key. The wire-up prevents a queued waiter from being
      promoted after its run has terminated.
    * `RunCancelled`, `RunFlaggedStuck`, `RunFailed` and `RunDeleted`, and a
      `RunPaused` run that is still paused, also stop the run's Overwatch
      workers (`stop_run_workers_later/2`). `RunControl.cancel_agent/1` cancels
      the agent first and the worker gets a wind-down window to finish on its
      own; whatever the Overwatch registry still lists for the run afterwards is
      stopped together with its agent. `RunControl` alone is not enough: the
      executor wipes it when it stops, right after dispatching `run.fail`, so a
      failed run's live worker would have nothing left to cancel.
    * `BeadsDbLeaseTransferred` — re-triggers admission for the run
      promoted to holder. Looks up the task projection by the new
      `acquired_task_id`, re-enters `RunAdmission.start/2`, and
      starts the run supervisor if the lease decision is now
      `:proceed`. Together with the queued-return contract, this
      is what drains the wait queue after a holder releases.
    * `{:utc_rollover, day}` — a timer armed for the next UTC midnight (`:now_fun` injects the
      clock) re-admits every project's deferred tasks: the daily thread cap clears then, and
      no event announces it. `ProjectResumed`, `ProjectUpdated` and a capacity-freeing
      `ProjectRunReservationReleased` re-admit them per project for the other refusals.
    * Run slots are per project (`run_slots:<project_id>`). Every terminal or pause event
      releases the run's slot on ITS project's stream (project from the run projection, else the
      task; an unresolvable project is warned about and left to the backstop sweep).
      `RunSlotTransferred` and `RunSlotAcquired` with `promoted: true` re-enter admission for the
      promoted run, and `ProjectUpdated` / `ProjectReactivated` rebalance that project's queue
      (`run_slots.promote` until the aggregate answers `{:ok, nil}`).
    * `ProjectSubjectAdopted` (mode `"move"`, TRD-017): each moved run that is still a WAITER on
      the source project's stream joins the back of the destination's queue (`run_slots.acquire`
      with `enqueue_only: true`), keeps its relative order among the moved runs, then leaves the
      source queue (`run_slots.remove_waiter`); the destination is rebalanced. A moved run that
      is not a waiter (running, finished) dispatches no slot command.
  The dispatcher is the bridge between the operator-facing task
  lifecycle and the supervised executor. Subscriptions are
  per-process and unlink automatically when the subscriber exits.
  """

  use GenServer
  require Logger

  alias ForemanServer.Work.RunPayload
  alias ForemanServer.{ProjectionStore, RunAdmission, Telemetry}
  alias ForemanServer.CommandGateway

  alias ForemanServer.Workflow.{
    BootReconciliation,
    LiveSteer,
    RunExecutor,
    RunSupervisor,
    Worktree
  }

  alias ForemanServer.Overwatch.{StopReport, WorkerSupervisor}
  alias ForemanServer.RunControl

  # How long the workers of a cancelled, failed, stuck, deleted or paused run get to wind down on
  # their own (the agent was just cancelled: the worker records its last events and exits)
  # before the ones still alive are stopped.
  @worker_wind_down_ms 10_000

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(init_arg \\ []) do
    GenServer.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  # `:now_fun` (`(-> DateTime.t())`, default `DateTime.utc_now/0`) is the clock the UTC-rollover
  # timer reads (`schedule_rollover/2`); a test injects one instead of waiting for midnight.
  # `:worker_wind_down_ms` (default `@worker_wind_down_ms`) is how long a stopped run's workers
  # get to finish on their own before they are stopped (`stop_run_workers_later/2`); a test
  # injects a short one.
  @impl true
  def init(init_arg) do
    now_fun = Keyword.get(init_arg, :now_fun, &DateTime.utc_now/0)
    wind_down_ms = Keyword.get(init_arg, :worker_wind_down_ms, @worker_wind_down_ms)
    state = schedule_rollover(%{now_fun: now_fun, worker_wind_down_ms: wind_down_ms}, now_fun.())

    case safe_subscribe() do
      :ok ->
        rebuild_steering_mailbox()
        {:ok, state}

      _other ->
        # ProjectionStore may not be up yet. Retry until it answers.
        Process.send_after(self(), :retry_subscribe, 50)
        {:ok, Map.put(state, :subscriber, :retrying)}
    end
  end

  @impl true
  def handle_info(:retry_subscribe, state) do
    case safe_subscribe() do
      :ok ->
        rebuild_steering_mailbox()
        {:noreply, %{state | subscriber: :subscribed}}

      _ ->
        Process.send_after(self(), :retry_subscribe, 50)
        {:noreply, state}
    end
  end

  # Same rationale as safe_dispatch_system/1 below: replay_existing: true
  # reads and replays the full committed event log inside ProjectionStore's
  # own handle_call, which grows with the event log's lifetime. subscribe/1
  # already raises its own GenServer.call timeout to 30s to make that
  # unlikely in practice, but a sufficiently large log (or a genuinely
  # wedged ProjectionStore) must still degrade into this module's existing
  # retry loop rather than crash Dispatcher's boot -- an uncaught
  # GenServer.call exit here is exactly the "sweep's own
  # ProjectionStore.list_tasks() GenServer.call timed out under load and
  # crashed Dispatcher itself" failure mode this bug's own history records.
  defp safe_subscribe do
    try do
      ProjectionStore.subscribe(replay_existing: true)
    catch
      :exit, exit_reason ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: ProjectionStore.subscribe exited: #{inspect(exit_reason)}"
        )

        {:error, {:subscribe_exit, exit_reason}}
    end
  end

  @task_dispatch_event_types ~w(TaskApproved TaskDispatched)
  @run_terminated_event_types ~w(RunCancelled RunFlaggedStuck RunCompleted RunFailed RunBlocked RunDeleted)
  # Subset of @run_terminated_event_types whose executor may still be
  # blocked on a live agent — RunCompleted and RunBlocked are excluded
  # because the executor is already finished or halting on its own for
  # those, so there is nothing left to cancel.
  @agent_killing_terminal_event_types ~w(RunCancelled RunFlaggedStuck RunFailed RunDeleted)
  # Terminal for good: a pending steer can never be taken afterwards. (RunBlocked /
  # RunFlaggedStuck can be reset and resumed, so they keep their queue.)
  @steer_losing_terminal_event_types ~w(RunCancelled RunCompleted RunFailed RunDeleted)
  @lease_promotion_event_types ~w(BeadsDbLeaseTransferred)
  @slot_promotion_event_types ~w(RunSlotTransferred RunSlotAcquired)
  @project_rebalance_event_types ~w(ProjectUpdated ProjectReactivated)
  @run_stop_event_types ~w(RunPaused)
  @run_resume_event_types ~w(RunResumed)
  @run_steer_event_types ~w(RunSteerQueued)
  @steer_reason "steer"

  for event_type <- @task_dispatch_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      apply_task_dispatch_handler(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      apply_task_dispatch_handler(unquote(event_type), envelope, state)
    end
  end

  for event_type <- @run_terminated_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_run_terminated(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_run_terminated(unquote(event_type), envelope, state)
    end
  end

  for event_type <- @lease_promotion_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_lease_promoted(envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_lease_promoted(envelope, state)
    end
  end

  for event_type <- @slot_promotion_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_slot_promoted(envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_slot_promoted(envelope, state)
    end
  end

  for event_type <- @run_stop_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_run_stopped(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_run_stopped(unquote(event_type), envelope, state)
    end
  end

  for event_type <- @run_resume_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_run_resumed(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_run_resumed(unquote(event_type), envelope, state)
    end
  end

  for event_type <- @run_steer_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_steer_queued(envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_steer_queued(envelope, state)
    end
  end

  # Admission refusals (project paused, daily thread cap, run limit) leave a
  # dispatched task with no run, and nothing else retries them: the
  # reconciler only retries runs that hold a reservation. So resuming a
  # project, changing its settings (a raised limit) or a finished run freeing
  # its reservation (`ProjectRunReservationReleased` for a terminal run; the
  # reconciler releases it AFTER the terminal event, so that is the point at
  # which the capacity is really free) re-admits them.
  #
  # A changed limit (`ProjectUpdated`) or a reactivated project also rebalances its slot queue
  # (TRD-007): waiting runs of THAT project are promoted FIFO up to its limit. The rebalance runs
  # first so a task re-admitted afterwards can never take capacity ahead of an older waiter.
  for event_type <- @project_rebalance_event_types do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_project_changed(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_project_changed(unquote(event_type), envelope, state)
    end
  end

  # A thread adopted into another project takes its waiting runs with it (TRD-017).
  @impl true
  def handle_info(
        {:projection_event, %{"event_type" => "ProjectSubjectAdopted"} = envelope},
        state
      ) do
    handle_subject_adopted(envelope, state)
  end

  def handle_info({:projection_event, %{event_type: "ProjectSubjectAdopted"} = envelope}, state) do
    handle_subject_adopted(envelope, state)
  end

  for event_type <- ~w(ProjectResumed ProjectRunReservationReleased) do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      readmit_deferred(unquote(event_type), envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      readmit_deferred(unquote(event_type), envelope, state)
    end
  end

  for event_type <- ~w(RunFollowUpRequested) do
    @impl true
    def handle_info({:projection_event, %{"event_type" => unquote(event_type)} = envelope}, state) do
      handle_followup_requested(envelope, state)
    end

    def handle_info({:projection_event, %{event_type: unquote(event_type)} = envelope}, state) do
      handle_followup_requested(envelope, state)
    end
  end

  @impl true
  def handle_info({:projection_event, _envelope}, state) do
    {:noreply, state}
  end

  # The daily thread cap clears at the UTC day boundary, and nothing else happens then: no event,
  # no setting change. A task refused for it (`daily_thread_cap_exceeded`) would stay deferred until
  # an operator resumed the project, edited a setting or another run freed its reservation, though
  # E1-S4 promises it is retried after the cap resets. So a timer armed for the next UTC midnight
  # (`schedule_rollover/2`) re-admits every project's deferred tasks, exactly as the events above
  # do. The message carries the day it was armed on: a timer that fires before the clock has
  # actually moved on (a stepped system clock) re-arms instead of re-admitting into a cap that has
  # not reset yet. Re-admitting a task that is still refused is harmless: it is refused again.
  def handle_info({:utc_rollover, armed_day}, %{now_fun: now_fun} = state) do
    now = now_fun.()
    state = schedule_rollover(state, now)

    if ForemanServer.ProjectLimits.day(now) == armed_day,
      do: {:noreply, state},
      else: readmit_all_deferred(state)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{steer_waits: waits} = state)
      when is_map_key(waits, ref) do
    {run_id, waits} = Map.pop(waits, ref)
    auto_resume_steered_run(run_id)
    {:noreply, %{state | steer_waits: waits}}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # A follow-up run (`run.followup.request`): admitted through the same `RunAdmission.start/2` as
  # every run, so the project's run-slot gate, the project limits and the pause/archive refusals apply. The
  # request is read back from the projection by run id (it has no task), which is also how a slot
  # promotion and a restart find it again.
  defp handle_followup_requested(envelope, state) do
    payload =
      case unwrap_data(envelope) do
        %_{} = struct -> Map.from_struct(struct)
        map -> map
      end

    run_id = payload[:run_id] || payload["run_id"]
    admit_followup(run_id, state)
  end

  defp admit_followup(run_id, state) when is_binary(run_id) and run_id != "" do
    with request when is_map(request) <- ProjectionStore.followup_request(run_id),
         false <- followup_terminal?(run_id) do
      run_payload = ForemanServer.Workflow.FollowUp.run_payload(request)
      task_proj = ForemanServer.Workflow.FollowUp.task_projection(request)

      case crash_resume_opts(run_id, run_payload.phase_specs) do
        :paused ->
          {:noreply, state}

        [] ->
          admit_and_start_run(
            run_payload,
            task_proj,
            nil,
            state,
            ForemanServer.Workflow.FollowUp.resume_opts(request)
          )

        resume_opts ->
          admit_and_start_run(run_payload, task_proj, nil, state, resume_opts)
      end
    else
      _ -> {:noreply, state}
    end
  end

  defp admit_followup(_run_id, state), do: {:noreply, state}

  defp followup_terminal?(run_id) do
    match?(%{terminal?: true}, ProjectionStore.run(run_id))
  end

  # Only reservation releases that mean "a run finished" free capacity for a
  # deferred task. A release after a failed start (`command_router`) or a
  # definitive retry rejection must NOT re-admit: the same task would be
  # refused again and release again, an unbounded loop.
  @capacity_freeing_release_reasons ~w(terminal_event terminal_run)

  defp handle_project_changed(event_type, envelope, state) do
    project_id = event_project_id(envelope)

    if is_binary(project_id) and project_id != "", do: rebalance(project_id)

    readmit_deferred(event_type, envelope, state)
  end

  # `ProjectSubjectAdopted` with `mode: "move"` re-homes a subject's runs on the read side; this
  # moves the ones that are WAITING in the source project's slot stream to the destination's.
  # Candidates are `moved.run_ids` plus the runs of `moved.task_ids`; only runs the source stream
  # still lists as waiters are touched, taken in source queue order so their relative order is kept.
  #
  # Order of effects: enqueue in the destination FIRST, then drop from the source. Both commands
  # are idempotent (a run already queued is a no-op; removing a non-waiter is a no-op) and the
  # event is replayed on boot, so a crash between the two leaves the run in both queues until the
  # replay finishes the move, never in neither (which would lose it). A failed enqueue skips the
  # removal so the run stays where it was.
  defp handle_subject_adopted(envelope, state) do
    payload = adoption_payload(envelope)
    destination = payload["project_id"]
    source = payload["from_project_id"]

    if payload["mode"] == "move" and present_id(destination) != nil and present_id(source) != nil and
         destination != source do
      candidates = adopted_run_candidates(payload)
      event_id = adoption_event_id(envelope, payload)

      moved =
        source
        |> source_waiter_ids()
        |> Enum.filter(&MapSet.member?(candidates, &1))

      Enum.each(moved, &move_waiter(&1, source, destination, event_id))
      if moved != [], do: rebalance(destination)
    end

    {:noreply, state}
  catch
    :exit, exit_reason ->
      Logger.warning(
        "ForemanServer.Workflow.Dispatcher: ProjectSubjectAdopted handling exited: #{inspect(exit_reason)}"
      )

      {:noreply, state}
  end

  defp adoption_payload(envelope) do
    case unwrap_data(envelope) do
      %_{} = struct -> struct |> Map.from_struct() |> stringify_keys()
      map -> stringify_keys(map)
    end
  end

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp adopted_run_candidates(payload) do
    moved =
      case payload["moved"] do
        %{} = moved -> stringify_keys(moved)
        _ -> %{}
      end

    task_ids = List.wrap(moved["task_ids"])

    task_runs =
      if task_ids == [] do
        []
      else
        for task <- ProjectionStore.list_tasks(),
            (Map.get(task, :task_id) || Map.get(task, "task_id")) in task_ids,
            run_id = Map.get(task, :run_id) || Map.get(task, "run_id"),
            is_binary(run_id),
            do: run_id
      end

    MapSet.new(List.wrap(moved["run_ids"]) ++ task_runs)
  end

  defp adoption_event_id(envelope, payload) do
    Map.get(envelope, :event_id) || Map.get(envelope, "event_id") ||
      "#{payload["subject_id"]}:#{payload["adopted_at"]}"
  end

  defp source_waiter_ids(project_id) do
    {state, _version} =
      ForemanServer.Aggregate.load(
        ForemanServer.Aggregates.RunSlots,
        ForemanServer.Aggregates.RunSlots.stream_id(project_id)
      )

    Enum.map(state.waiters, & &1.run_id)
  end

  defp move_waiter(run_id, source, destination, event_id) do
    alias ForemanServer.Aggregates.RunSlots

    enqueue = %{
      type: "run_slots.acquire",
      command_id: "run-slots:adopt-waiter:#{run_id}:#{event_id}",
      aggregate_id: RunSlots.stream_id(destination),
      payload: %{
        run_id: run_id,
        project_id: destination,
        capacity: RunAdmission.project_capacity(destination),
        enqueue_only: true
      }
    }

    case CommandGateway.dispatch_system(enqueue) do
      {:ok, _} ->
        removal = %{
          type: "run_slots.remove_waiter",
          command_id: "run-slots:adopt-waiter-remove:#{run_id}:#{event_id}",
          aggregate_id: RunSlots.stream_id(source),
          payload: %{run_id: run_id, project_id: source}
        }

        # Until this lands the run waits in both queues; the boot replay of the adoption event
        # finishes the move if it does not.
        case CommandGateway.dispatch_system(removal) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "ForemanServer.Workflow.Dispatcher: run #{run_id} adopted into #{destination} could " <>
                "not leave the #{source} queue (#{inspect(reason)}); the replay will retry"
            )
        end

      {:error, reason} ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: adopting waiting run #{run_id} into #{destination} " <>
            "failed to enqueue (#{inspect(reason)}); it stays queued on #{source}"
        )
    end
  end

  defp event_project_id(envelope) do
    payload =
      case unwrap_data(envelope) do
        %_{} = struct -> Map.from_struct(struct)
        map -> map
      end

    payload["project_id"] || payload[:project_id]
  end

  # Promotes the project's waiting runs, head first, for as long as its stream says capacity is
  # free (`run_slots.promote` answers `{:ok, nil}` once it is not or the queue is empty). The
  # promotion events come back through `handle_slot_promoted/2`, which is what starts each run;
  # this only moves the queue. Bounded by the limit (a project can never need more promotions than
  # that) and by the first error, so a wedged aggregate cannot spin the Dispatcher.
  defp rebalance(project_id) do
    capacity = RunAdmission.project_capacity(project_id)
    promote_waiters(project_id, capacity, max(capacity, 0))
  catch
    :exit, exit_reason ->
      Logger.warning(
        "ForemanServer.Workflow.Dispatcher: rebalance of #{project_id} exited: #{inspect(exit_reason)}"
      )

      :ok
  end

  defp promote_waiters(_project_id, _capacity, 0), do: :ok

  defp promote_waiters(project_id, capacity, remaining) do
    # Not idempotent by id on purpose: `run_slots.promote` is state-based (it emits only while a
    # waiter and free capacity exist), so a repeat is a no-op, never a double promotion.
    command = %{
      type: "run_slots.promote",
      command_id:
        "run_slots:rebalance:#{project_id}:#{System.system_time(:millisecond)}:" <>
          Integer.to_string(System.unique_integer([:positive, :monotonic])),
      aggregate_id: ForemanServer.Aggregates.RunSlots.stream_id(project_id),
      payload: %{project_id: project_id, capacity: capacity}
    }

    case CommandGateway.dispatch_system(command) do
      {:ok, nil} ->
        :ok

      {:ok, _promoted} ->
        promote_waiters(project_id, capacity, remaining - 1)

      {:error, reason} ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: rebalance of #{project_id} stopped: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp readmit_deferred(event_type, envelope, state) do
    # The recorded event's data is a typed struct (no Access behaviour).
    payload =
      case unwrap_data(envelope) do
        %_{} = struct -> Map.from_struct(struct)
        map -> map
      end

    project_id = payload["project_id"] || payload[:project_id]
    reason = payload["reason"] || payload[:reason]

    cond do
      not (is_binary(project_id) and project_id != "") ->
        {:noreply, state}

      event_type == "ProjectRunReservationReleased" and
          reason not in @capacity_freeing_release_reasons ->
        {:noreply, state}

      true ->
        project_id
        |> ProjectionStore.deferred_task_ids()
        |> readmit_tasks(state)
    end
  end

  defp readmit_tasks(task_ids, state) do
    Enum.reduce(task_ids, {:noreply, state}, fn task_id, _acc ->
      dispatch_task_projection(task_id, state)
    end)
  end

  # Every project's deferred tasks, whatever refused them: the same set the events above re-admit
  # per project. An exit from the projection (it is mid-restart) is logged, never raised: this
  # timer re-arms itself first, and a crash here would drop the Dispatcher's subscription.
  defp readmit_all_deferred(state) do
    ProjectionStore.list_projects()
    |> Enum.flat_map(&ProjectionStore.deferred_task_ids(&1.project_id))
    |> readmit_tasks(state)
  catch
    :exit, exit_reason ->
      Logger.warning(
        "ForemanServer.Workflow.Dispatcher: UTC rollover re-admission exited: #{inspect(exit_reason)}"
      )

      {:noreply, state}
  end

  # Arms the one timer that fires at the next UTC midnight after `now` (the instant
  # `ProjectLimits.resets_at/1` reports as the cap's reset). A timer still pending from an earlier
  # call is cancelled, so there is only ever one chain.
  defp schedule_rollover(state, now) do
    case Map.get(state, :rollover_timer) do
      nil -> :ok
      pending -> Process.cancel_timer(pending)
    end

    delay_ms =
      max(DateTime.diff(ForemanServer.ProjectLimits.resets_at(now), now, :millisecond), 1)

    message = {:utc_rollover, ForemanServer.ProjectLimits.day(now)}

    Map.put(state, :rollover_timer, Process.send_after(self(), message, delay_ms))
  end

  defp apply_task_dispatch_handler(event_type, envelope, state) do
    dispatch_task_event(event_type, envelope, state)
  end

  defp dispatch_task_event("TaskApproved", envelope, state),
    do: handle_task_approved(envelope, state)

  defp dispatch_task_event("TaskDispatched", envelope, state),
    do: handle_task_dispatched(envelope, state)

  defp handle_run_terminated(event_type, envelope, state) do
    payload = unwrap_data(envelope)
    run_id = payload["run_id"] || payload[:run_id]
    reason = payload["reason"] || payload[:reason] || terminal_reason_from_event_type(event_type)

    if is_binary(run_id) and run_id != "" do
      if event_type in @agent_killing_terminal_event_types do
        RunControl.request(run_id, :cancel)
        RunControl.cancel_agent(run_id)
        stop_run_workers_later(run_id, state)
      end

      if event_type == "RunDeleted", do: Worktree.clean_for_run(run_id)

      # A steer the run ended without taking must surface, not stay pending forever.
      if event_type in @steer_losing_terminal_event_types do
        Task.start(fn ->
          LiveSteer.undeliver_pending(run_id, terminal_reason_from_event_type(event_type))
        end)
      end

      # A cancel is the one ended run whose task and issue nothing else settles (the executor stops
      # without a `task.execution_*` or a provider `fail`), so its acknowledgement carries the outcome
      # that settles the task and hands the issue back. It is taken from the event type, never from
      # `reason`: a cancel's reason is the operator's own text.
      outcome = if event_type == "RunCancelled", do: "cancelled"
      BootReconciliation.run_terminated(run_id, reason, outcome)
      terminate_lease(run_id, reason)
      terminate_slot(run_id, reason)
    end

    {:noreply, state}
  end

  # RunPaused does NOT route through handle_run_terminated/3:
  # `BootReconciliation.run_terminated/2` reopens the provider issue on
  # the assumption the run is over, which is wrong for a pause the
  # operator expects to resume. A paused run still releases its slot and
  # Beads lease (below) so it does not hold either resource for the
  # duration of the pause.
  defp handle_run_stopped(_event_type, envelope, state) do
    payload = unwrap_data(envelope)
    run_id = payload["run_id"] || payload[:run_id]

    # Boot replays every historical event: a RunPaused whose run has since
    # resumed, finished or failed is history, not a command. Acting on it
    # would stamp a pause intent on, and release the slot/lease of, a run that
    # is no longer paused.
    if is_binary(run_id) and run_id != "" and run_paused?(run_id) do
      RunControl.request(run_id, :pause)

      case RunControl.cancel_agent(run_id) do
        :ok ->
          :ok

        {:error, :no_agent} ->
          Logger.info(
            "ForemanServer.Workflow.Dispatcher: run.pause for #{run_id} had no active agent to cancel"
          )
      end

      stop_run_workers_later(run_id, state)

      terminate_lease(run_id, "run_paused")
      terminate_slot(run_id, "run_paused")
    end

    state =
      if is_binary(run_id) and steer_pause?(payload) and run_paused?(run_id),
        do: schedule_steer_resume(run_id, state),
        else: state

    {:noreply, state}
  end

  defp run_paused?(run_id) do
    match?(%{status: "paused"}, ProjectionStore.run(run_id))
  end

  # The run is stopped (paused, or over) and its agent has been told to stop. That alone does not
  # make sure no agent is left: `RunControl` is an ETS cache the executor wipes in `terminate/2`,
  # so by the time a `RunFailed` lands `cancel_agent/1` can find nothing to cancel while the run's
  # worker is alive and still writing into the worktree, and a relaunch would add a second
  # writer. The Overwatch registry is the authoritative list of a run's workers.
  #
  # The worker a cancel did reach winds down by itself (it records the cancelled turn's session
  # and usage and delivers its result), so it gets `worker_wind_down_ms` to do that: stopping it
  # in the same instant would race it and lose those events. Whatever is still registered when
  # the time is up is a stray. Detached: stopping one can take seconds and must not hold up the
  # projection subscriber.
  defp stop_run_workers_later(run_id, state) do
    wind_down_ms = Map.get(state, :worker_wind_down_ms, @worker_wind_down_ms)

    Task.start(fn ->
      case WorkerSupervisor.await_run_workers_exit(run_id, wind_down_ms) do
        :ok -> :ok
        {:error, :timeout} -> stop_stray_workers(run_id)
      end
    end)

    :ok
  end

  defp stop_stray_workers(run_id) do
    if run_stopped?(run_id) do
      %StopReport{stopped: stopped} = WorkerSupervisor.stop_run_workers(run_id)

      if stopped != [] do
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: run #{run_id} ended with #{length(stopped)} " <>
            "worker(s) still alive; stopped them",
          run_id: run_id,
          operation: "dispatcher.stop_run_workers"
        )
      end
    else
      Logger.info(
        "ForemanServer.Workflow.Dispatcher: run #{run_id} is running again (resumed or reset) " <>
          "after its workers were given time to wind down; leaving its worker alone",
        run_id: run_id,
        operation: "dispatcher.stop_run_workers"
      )
    end
  end

  # Still stopped: terminal, paused, or no longer projected. A run resumed or reset while its
  # workers wound down owns a live worker that must not be touched, and the same check keeps a
  # replayed historical event (a restarted Dispatcher re-reads the whole log) from stopping the
  # worker of a run that has been revived since.
  defp run_stopped?(run_id) do
    case ProjectionStore.run(run_id) do
      nil -> true
      %{terminal?: true} -> true
      %{status: "paused"} -> true
      %{} -> false
    end
  end

  # ---------------------------------------------------------------------
  # Operator steering (E6-S4). v1 steering is pause -> resume with the
  # message injected into the rebuilt phase prompt. The durable queue is the
  # projection (`ProjectionStore.pending_steering/1`); `RunControl`'s ETS
  # mailbox is a cache that every pause/resume wipes, so every decision
  # below reads the projection, never the mailbox.
  # ---------------------------------------------------------------------
  defp handle_steer_queued(envelope, state) do
    payload = unwrap_data(envelope)
    run_id = payload["run_id"] || payload[:run_id]
    message_id = payload["message_id"] || payload[:message_id]

    with true <- is_binary(run_id) and run_id != "",
         %{message_id: _} = message <- pending_steer_message(run_id, message_id) do
      RunControl.push_message(
        run_id,
        Map.take(message, [:message_id, :text, :approval_mode_override])
      )

      case ProjectionStore.run(run_id) do
        %{status: status} when status in ["in_progress", "awaiting_worker"] ->
          steer_running_run(run_id, message_id, message)

        _already_paused_or_terminal ->
          :ok
      end
    end

    {:noreply, state}
  end

  # Mid-phase steering first: a running live-input agent takes the message in its
  # own session without a pause. Anything else (provider without streaming input,
  # no agent between phases, input already closed) falls back to pause -> resume.
  defp steer_running_run(run_id, message_id, message) do
    case LiveSteer.deliver(run_id, message) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.info(
          "ForemanServer.Workflow.Dispatcher: no live steering for #{run_id} (#{inspect(reason)}); pausing to resume with the message",
          run_id: run_id,
          operation: "dispatcher.steer_fallback"
        )

        safe_dispatch_system(%{
          type: "run.pause",
          command_id: "steer-pause:#{run_id}:#{message_id}",
          aggregate_id: "run:#{run_id}",
          payload: %{run_id: run_id, reason: @steer_reason}
        })
    end
  end

  defp pending_steer_message(run_id, message_id) when is_binary(message_id) do
    Enum.find(ProjectionStore.pending_steering(run_id), &(&1.message_id == message_id))
  end

  defp pending_steer_message(_run_id, _message_id), do: nil

  defp steer_pause?(payload), do: (payload["reason"] || payload[:reason]) == @steer_reason

  # The paused run's executor may still be unwinding (committing partial
  # work); starting a second one under the same registry name would fail,
  # so wait for the old process to exit before resuming.
  defp schedule_steer_resume(run_id, state) do
    case RunExecutor.pid_for(run_id) do
      nil ->
        auto_resume_steered_run(run_id)
        state

      pid ->
        ref = Process.monitor(pid)
        Map.update(state, :steer_waits, %{ref => run_id}, &Map.put(&1, ref, run_id))
    end
  end

  # Resumes only a run that is still paused, has pending steering, and whose
  # pending messages all allow auto-resume. A pause nobody steered (no
  # pending message) is never resumed here.
  defp auto_resume_steered_run(run_id) do
    with %{status: "paused"} <- ProjectionStore.run(run_id),
         [first | _] = pending <- ProjectionStore.pending_steering(run_id),
         true <- Enum.all?(pending, & &1.resume) do
      safe_dispatch_system(%{
        type: "run.resume",
        command_id: "steer-resume:#{run_id}:#{first.message_id}",
        aggregate_id: "run:#{run_id}",
        payload: %{run_id: run_id, reason: @steer_reason}
      })
    else
      _ -> :ok
    end
  end

  # Re-populates the mailbox cache for live runs after a restart.
  @doc false
  @spec rebuild_steering_mailbox() :: :ok
  def rebuild_steering_mailbox do
    for %{run_id: run_id, terminal?: false} <- ProjectionStore.list_runs(),
        message <- ProjectionStore.pending_steering(run_id) do
      RunControl.push_message(
        run_id,
        Map.take(message, [:message_id, :text, :approval_mode_override])
      )
    end

    :ok
  catch
    :exit, exit_reason ->
      Logger.warning(
        "ForemanServer.Workflow.Dispatcher: steering mailbox rebuild exited: #{inspect(exit_reason)}"
      )

      :ok
  end

  # Releases the run's slot on ITS project's stream (`run_slots:<project_id>`). The project comes
  # from the run projection, else the task that owns the run (a deleted run's projection can be
  # gone). A run whose project cannot be resolved (legacy run, nil project) is warned about and
  # left alone: nothing here may guess a stream, and the backstop sweep over every project stream
  # (`RunLifecycleReconciler`) releases the slot later.
  defp terminate_slot(run_id, reason) do
    case resolve_run_project(run_id) do
      nil ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: cannot resolve the project of run #{run_id}; " <>
            "run_slots release (#{reason}) skipped, the backstop sweep will release it"
        )

        :ok

      project_id ->
        safe_dispatch_system(
          ForemanServer.Aggregates.RunSlots.release_command(project_id, run_id, reason)
        )

        # A run that ended while still queued (a resumed run) is a waiter, not a holder, so the
        # release above is a no-op for it: drop it so it is never promoted. No-op otherwise.
        safe_dispatch_system(%{
          type: "run_slots.remove_waiter",
          command_id:
            "run_slots:remove_waiter:#{run_id}:#{System.system_time(:millisecond)}:" <>
              Integer.to_string(System.unique_integer([:positive, :monotonic])),
          aggregate_id: ForemanServer.Aggregates.RunSlots.stream_id(project_id),
          payload: %{run_id: run_id, project_id: project_id}
        })
    end
  end

  defp resolve_run_project(run_id) do
    run_project_id(run_id) || task_project_id(run_id) || followup_project_id(run_id)
  end

  # A follow-up run waiting for a slot has no task and no run stream yet; its request names the project.
  defp followup_project_id(run_id) do
    case ProjectionStore.followup_request(run_id) do
      %{} = request -> present_id(Map.get(request, :project_id) || Map.get(request, "project_id"))
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp run_project_id(run_id) do
    case ProjectionStore.run(run_id) do
      %{} = run -> present_id(Map.get(run, :project_id) || Map.get(run, "project_id"))
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp task_project_id(run_id) do
    run_id
    |> ProjectionStore.tasks_by_run_id()
    |> Enum.find_value(fn task ->
      present_id(Map.get(task, :project_id) || Map.get(task, "project_id"))
    end)
  catch
    :exit, _ -> nil
  end

  defp present_id(id) when is_binary(id) and id != "", do: id
  defp present_id(_), do: nil

  defp terminate_lease(run_id, reason) do
    with {:ok, db_path} <- db_path_for_run(run_id) do
      ms = System.system_time(:millisecond)
      lease_stream_id = ForemanServer.Aggregates.BeadsDbLease.stream_id(db_path)

      safe_dispatch_system(%{
        type: "lease.release",
        command_id: "workflow:dispatcher:lease-release:#{run_id}:#{ms}",
        aggregate_id: lease_stream_id,
        payload: %{
          db_path: db_path,
          run_id: run_id,
          released_at_ms: ms,
          reason: reason
        }
      })

      safe_dispatch_system(%{
        type: "lease.remove_waiter",
        command_id: "workflow:dispatcher:lease-remove-waiter:#{run_id}:#{ms}",
        aggregate_id: lease_stream_id,
        payload: %{
          db_path: db_path,
          run_id: run_id,
          removed_at_ms: ms,
          reason: reason
        }
      })
    else
      _ -> :ok
    end
  end

  # Best-effort dispatch used from terminal-event reactions: the target
  # aggregate actor can legitimately be mid-restart (a crash, or a test's
  # deliberate reset) when these fire. A GenServer.call exit from the
  # target dying mid-call must not crash this always-on Dispatcher — that
  # would drop its ProjectionStore subscription and stall admission for
  # every other in-flight run until it restarts and resubscribes.
  defp safe_dispatch_system(command) do
    try do
      _ = CommandGateway.dispatch_system(command)
      :ok
    catch
      :exit, exit_reason ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: #{command.type} dispatch for #{inspect(command.aggregate_id)} exited: #{inspect(exit_reason)}"
        )

        :ok
    end
  end

  # Same rationale as safe_dispatch_system, for the multi-actor admission
  # path (the project's run-slot stream, the Beads lease, the run aggregate). Any of
  # those actors can be mid-restart when RunAdmission.start/2 calls into
  # them; an uncaught exit here must not crash this always-on Dispatcher.
  defp safe_run_admission_start(project_id, payload) do
    try do
      RunAdmission.start(project_id, payload)
    catch
      :exit, exit_reason ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: RunAdmission.start for #{inspect(Map.get(payload, :run_id))} exited: #{inspect(exit_reason)}"
        )

        {:error, {:run_admission_exit, exit_reason}}
    end
  end

  # Locate the Beads database path bound to the run by inspecting the
  # task projection for that run. Returns `:error` when the run is not
  # associated with a Beads workflow or has no projection yet.
  defp db_path_for_run(run_id) do
    case ProjectionStore.tasks_by_run_id(run_id) do
      [task | _] when is_map(task) ->
        task
        |> beads_db_path_from_task()
        |> case do
          nil -> {:error, :no_beads_db_path}
          path -> {:ok, path}
        end

      _ ->
        {:error, :no_task_projection}
    end
  end

  defp beads_db_path_from_task(task) do
    snapshot =
      Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

    impl = Map.get(snapshot, :implementation) || Map.get(snapshot, "implementation") || %{}

    Map.get(impl, :beads_database_path) ||
      Map.get(impl, "beads_database_path")
  end

  defp terminal_reason_from_event_type("RunCancelled"), do: "run_cancelled"
  defp terminal_reason_from_event_type("RunFlaggedStuck"), do: "run_flagged_stuck"
  defp terminal_reason_from_event_type("RunCompleted"), do: "run_completed"
  defp terminal_reason_from_event_type("RunFailed"), do: "run_failed"
  defp terminal_reason_from_event_type("RunBlocked"), do: "run_blocked"
  defp terminal_reason_from_event_type("RunDeleted"), do: "run_removed"
  defp terminal_reason_from_event_type(_), do: "run_terminated"

  defp handle_task_approved(envelope, state) do
    payload = unwrap_data(envelope)
    task_id = payload["task_id"] || payload[:task_id]
    approval_id = payload["approval_id"] || payload[:approval_id]

    if is_binary(task_id) and task_id != "" and is_binary(approval_id) and approval_id != "" and
         task_ready_for_approval?(task_id, approval_id) do
      # Deterministic command_id keyed on (task_id, approval_id) so retries of
      # the same approval collapse through CommandRouter's idempotency path,
      # but a fresh approval for a re-approved task produces a new dispatch.
      # Uses safe_dispatch_system: the task aggregate actor can legitimately
      # be mid-restart (crash, or a test's deliberate reset) when this
      # fires, and an uncaught exit here would crash this always-on
      # Dispatcher, dropping its ProjectionStore subscription and losing
      # every other event queued in its mailbox at the moment of the crash.
      safe_dispatch_system(%{
        type: "task.dispatch",
        command_id: "workflow:dispatcher:task-dispatch:#{task_id}:#{approval_id}",
        aggregate_id: "task:#{task_id}",
        payload: %{task_id: task_id}
      })

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  defp handle_task_dispatched(envelope, state) do
    payload = unwrap_data(envelope)
    task_id = payload["task_id"] || payload[:task_id]

    if is_binary(task_id) and task_id != "" do
      dispatch_task_projection(task_id, state)
    else
      {:noreply, state}
    end
  end

  defp dispatch_task_projection(task_id, state) do
    case ProjectionStore.task_projection(task_id) do
      nil ->
        {:noreply, state}

      %{
        status: "in_progress",
        run_id: _,
        task_id: _,
        project_id: _,
        approval_id: _,
        workflow_snapshot: _
      } = task_proj ->
        case safe_from_task_projection(task_proj) do
          {:ok, run_payload} ->
            dispatch_run_payload(run_payload, task_proj, task_id, state)

          {:error, formatted} ->
            Logger.error(
              "ForemanServer.Workflow.Dispatcher: TaskDispatched handling hit a malformed projection shape: " <>
                formatted
            )

            {:noreply, state}
        end

      _task_proj ->
        {:noreply, state}
    end
  end

  # Scoped narrowly to the projection-to-payload conversion, which is
  # where a malformed/incomplete historical projection shape (a missing
  # required field failing a function head or struct/map pattern match)
  # actually raises. This function now runs against the ENTIRE
  # accumulated event history on every Dispatcher restart, not just live
  # events -- an exposure that did not exist before that change. A
  # malformed or partial projection shape anywhere in that history
  # (verified live: a task_projection missing run_id/project_id/
  # approval_id/workflow_snapshot reaching RunPayload.from_task_projection/1's
  # required-field match) must degrade to a logged skip, not crash this
  # always-on Dispatcher -- an uncaught crash here restarts Dispatcher,
  # which replays the SAME historical event again on the next boot,
  # which crashes again: an unbounded crash loop that exhausts the
  # supervisor's restart budget and takes the whole application down.
  # Reproduced in CI (506 failures, "no process ... possibly because its
  # application isn't started" cascading from exactly this crash).
  #
  # Deliberately scoped to ONLY this conversion, not the whole dispatch
  # path below: RunAdmission.start/2 and RunSupervisor.start_run/2 have
  # their own exit-shielding (safe_run_admission_start/2) for the
  # mid-restart-actor case, but a genuine defect inside them (e.g. a
  # KeyError from a real logic bug) must propagate and crash loudly, not
  # be silently misattributed to "malformed historical projection data".
  defp safe_from_task_projection(task_proj) do
    {:ok, RunPayload.from_task_projection(task_proj)}
  rescue
    e in [FunctionClauseError, MatchError, KeyError, BadMapError] ->
      {:error, Exception.format(:error, e, __STACKTRACE__)}
  end

  defp dispatch_run_payload(run_payload, task_proj, task_id, state) do
    # A run that already exists and is not terminal was started by a previous
    # server (boot replays its TaskDispatched). Starting it as a fresh run would
    # try to provision a worktree that is already there; it must resume.
    case crash_resume_opts(run_payload.run_id, run_payload.phase_specs) do
      # An operator pause survives restarts: replay must not restart the run.
      :paused ->
        {:noreply, state}

      # An ended run is never launched again. What stops a replayed `run.start` otherwise is the
      # run-slot gate its terminal event armed, and a release the dispatcher could not dispatch
      # (`safe_dispatch_system` discards it) leaves that gate open.
      :terminal ->
        Logger.info(
          "ForemanServer.Workflow.Dispatcher: not launching #{run_payload.run_id} for task #{task_id}: the run has ended"
        )

        {:noreply, state}

      resume_opts ->
        admit_and_start_run(run_payload, task_proj, task_id, state, resume_opts)
    end
  end

  defp admit_and_start_run(run_payload, task_proj, task_id, state, resume_opts) do
    # RunAdmission.start dispatches through several aggregate actors
    # (the project's run-slot stream, the Beads lease, the run aggregate). Any of
    # them can legitimately be mid-restart (crash, or a test's
    # deliberate reset) when this fires; an uncaught exit here would
    # crash this always-on Dispatcher, dropping its ProjectionStore
    # subscription and losing every other event queued in its mailbox.
    result =
      safe_run_admission_start(run_payload.project_id, %{
        run_id: run_payload.run_id,
        task_id: run_payload.task_id,
        project_id: run_payload.project_id,
        approval_id: run_payload.approval_id,
        workflow_snapshot: run_payload.workflow_snapshot,
        phase_specs: run_payload.phase_specs
      })

    case result do
      {:ok, :slot_queued} ->
        # RunAdmission decided this run must wait for a free run slot;
        # do NOT start the supervisor. A RunSlotTransferred promotion
        # will re-enter admission for this run via handle_slot_promoted.
        {:noreply, state}

      {:ok, :queued} ->
        # RunAdmission decided this run is a Beads-DB waiter;
        # do NOT start the supervisor. The lease aggregate will
        # emit BeadsDbLeaseTransferred when the holder releases
        # and promotes this waiter; a re-dispatch at that point
        # will succeed.
        {:noreply, state}

      {:ok, _} ->
        ForemanServer.Workflow.RunSupervisor.start_run(
          run_payload.run_id,
          task_proj,
          resume_opts
        )

        {:noreply, state}

      {:error, reason} ->
        state = log_admission_failure(state, task_id, reason)

        Telemetry.run_dispatcher_admission_failed(
          task_id: task_id,
          reason: inspect(reason),
          reason_code: admission_reason_code(reason)
        )

        note_deferral(run_payload.project_id, task_id, reason)

        {:noreply, state}
    end
  end

  # A stranded task is re-admitted on every tick that touches it, so its refusal is
  # logged at `error` ONCE per `{task_id, reason}` (kept in `state.logged_admission_failures`)
  # and at `debug` for every repeat, instead of a `warning` per tick (kata `teak`).
  defp log_admission_failure(state, task_id, reason) do
    key = {task_id, reason}
    seen = Map.get(state, :logged_admission_failures, MapSet.new())

    if MapSet.member?(seen, key) do
      Logger.debug(
        "ForemanServer.Workflow.Dispatcher: admission still failing for task #{task_id}: #{inspect(reason)}"
      )

      state
    else
      Logger.error(
        "ForemanServer.Workflow.Dispatcher: admission failed for task #{task_id}: #{inspect(reason)}"
      )

      Map.put(state, :logged_admission_failures, MapSet.put(seen, key))
    end
  end

  @deferral_reason_codes [:daily_thread_cap_exceeded, :run_limit_exceeded, :project_paused]

  # Durable, idempotent counter of genuine admission refusals (cap, run limit,
  # pause), read by the usage/limits surfaces. Best effort: this runs in the
  # Dispatcher's subscriber loop, so a failed command or a dead actor is
  # logged and never raised.
  defp note_deferral(project_id, task_id, reason) do
    code = admission_reason_code(reason)

    if code in @deferral_reason_codes and is_binary(project_id) and is_binary(task_id) do
      day = ForemanServer.ProjectLimits.day(DateTime.utc_now())
      command_id = "deferral:#{task_id}:#{code}:#{day}"

      try do
        case CommandGateway.dispatch_system(%{
               command_id: command_id,
               aggregate_id: "project:#{project_id}",
               type: "project.note_deferral",
               payload: %{
                 project_id: project_id,
                 task_id: task_id,
                 reason: Atom.to_string(code),
                 command_id: command_id
               }
             }) do
          {:ok, _} ->
            :ok

          other ->
            Logger.warning(
              "ForemanServer.Workflow.Dispatcher: could not record deferral for #{task_id}: #{inspect(other)}"
            )
        end
      catch
        kind, error ->
          Logger.warning(
            "ForemanServer.Workflow.Dispatcher: deferral record for #{task_id} #{kind}: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  # Typed reason atom for the admission-failed telemetry (`:project_paused`,
  # `:daily_thread_cap_exceeded`, `:run_limit_exceeded`, ...), so dashboards and
  # alerts do not have to parse `inspect/1` text.
  defp admission_reason_code({code, _detail}) when is_atom(code), do: code
  defp admission_reason_code({code, _detail, _more}) when is_atom(code), do: code
  defp admission_reason_code(code) when is_atom(code), do: code
  defp admission_reason_code(_other), do: :unknown

  defp task_ready_for_approval?(task_id, approval_id) do
    case ProjectionStore.task_projection(task_id) do
      %{status: "ready", approval_id: ^approval_id} -> true
      _ -> false
    end
  end

  defp unwrap_data(%{data: data}), do: unwrap_data(data)
  defp unwrap_data(%{"data" => data}), do: unwrap_data(data)
  defp unwrap_data(map) when is_map(map), do: map
  defp unwrap_data(_), do: %{}

  defp extract_phase_specs(task) do
    snapshot = Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

    case Map.get(snapshot, :phases) || Map.get(snapshot, "phases") do
      phases when is_list(phases) -> phases
      _ -> []
    end
  end

  defp handle_lease_promoted(envelope, state) do
    payload = unwrap_data(envelope)
    promoted_run_id = payload["acquired_run_id"] || payload[:acquired_run_id]
    acquired_task_id = payload["acquired_task_id"] || payload[:acquired_task_id]

    cond do
      not (is_binary(promoted_run_id) and promoted_run_id != "") ->
        {:noreply, state}

      not (is_binary(acquired_task_id) and acquired_task_id != "") ->
        {:noreply, state}

      true ->
        re_dispatch_promoted(acquired_task_id, promoted_run_id, state)
    end
  end

  # Handle slot promotion:

  # Handle slot promotion: a waiter promoted to holder (`RunSlotTransferred`, or
  # `RunSlotAcquired` with `promoted: true` from `run_slots.promote`) re-enters admission so it can
  # proceed. An ordinary `RunSlotAcquired` is a run that took a free slot itself and is already on
  # its way, so it is ignored. Recorded event data is a typed struct (no Access behaviour).
  defp handle_slot_promoted(envelope, state) do
    payload =
      case unwrap_data(envelope) do
        %_{} = struct -> Map.from_struct(struct)
        map -> map
      end

    acquired_run_id =
      payload["acquired_run_id"] || payload[:acquired_run_id] ||
        promoted_acquire_run_id(payload)

    if is_binary(acquired_run_id) and acquired_run_id != "" do
      reenter_slot_admission(acquired_run_id, state)
    else
      {:noreply, state}
    end
  end

  defp promoted_acquire_run_id(payload) do
    if (payload["promoted"] || payload[:promoted]) == true,
      do: payload["run_id"] || payload[:run_id]
  end

  defp reenter_slot_admission(run_id, state) do
    case safe_run_projection(run_id) do
      # A run that already ended must not be started by a stale or replayed promotion, and the
      # promotion made it a holder: release that slot or the queue behind it stays blocked.
      %{terminal?: true} ->
        terminate_slot(run_id, "terminal_run")
        {:noreply, state}

      %{status: "paused"} ->
        terminate_slot(run_id, "run_paused")
        {:noreply, state}

      # A run that exists (a resumed run that queued) is resumed, not started: `run.start` would
      # be rejected for a run that already exists, and that rejection releases the slot.
      %{} ->
        if Registry.lookup(ForemanServer.RunExecutorRegistry, run_id) == [],
          do: resume_run(run_id, state),
          else: {:noreply, state}

      _no_run_yet ->
        start_promoted_run(run_id, state)
    end
  end

  defp safe_run_projection(run_id) do
    ProjectionStore.run(run_id)
  catch
    :exit, _ -> nil
  end

  # Task statuses that must not have a run started on their behalf. An operator can close or fail
  # a task while its run is still queued for a slot; the promotion must not resurrect it.
  #
  # "blocked" is deliberately absent. It is a recoverable status (`Aggregates.Task` accepts
  # `"blocked" -> "open"`), so promotion starts its run like any other startable
  # status. Terminating on it would release the slot with `"task_blocked"`, which is not in
  # `@capacity_freeing_release_reasons`, so `remove_waiter/2` would never re-dispatch the run.
  @non_startable_task_statuses ~w(closed failed)

  defp start_promoted_run(run_id, state) do
    # Find the task associated with this run to build the admission payload.
    # A run is associated with exactly one task during dispatch.
    case ProjectionStore.tasks_by_run_id(run_id) do
      [] ->
        case ProjectionStore.followup_request(run_id) do
          nil ->
            Logger.warning("handle_slot_promoted: no task found for run #{run_id}")
            {:noreply, state}

          _request ->
            admit_followup(run_id, state)
        end

      # The task already acknowledged this run as ended (an operator cancelled it while it waited
      # for the slot): promoting it must not start it. The slot it was just handed is released.
      [%{acknowledged_run_id: ^run_id} | _] ->
        Logger.info(
          "handle_slot_promoted: not starting #{run_id}: its task acknowledged it as ended"
        )

        terminate_slot(run_id, "run_cancelled")
        {:noreply, state}

      # `TaskUpdated` and `TaskExecutionCompleted` move only `status`, never `acknowledged_run_id`,
      # so the clause above cannot see a task the operator ended while its run queued. Re-read the
      # status at promotion time and hand the slot back instead of starting a dead task's run.
      [%{status: status} | _] when status in @non_startable_task_statuses ->
        Logger.info("handle_slot_promoted: not starting #{run_id}: its task is #{status}")

        terminate_slot(run_id, "task_#{status}")
        {:noreply, state}

      [task | _] ->
        phase_specs = extract_phase_specs(task)
        project_id = Map.get(task, :project_id) || Map.get(task, "project_id")
        approval_id = Map.get(task, :approval_id) || Map.get(task, "approval_id")

        workflow_snapshot =
          Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

        payload = %{
          run_id: run_id,
          task_id: Map.get(task, :task_id) || Map.get(task, "task_id"),
          project_id: project_id,
          approval_id: approval_id,
          workflow_snapshot: workflow_snapshot,
          phase_specs: phase_specs
        }

        launch_opts = crash_resume_opts(run_id, phase_specs)

        result =
          if is_list(launch_opts) do
            safe_run_admission_start(project_id, payload)
          else
            {:skipped, launch_opts}
          end

        case result do
          {:ok, :slot_queued} ->
            {:noreply, state}

          {:ok, :queued} ->
            {:noreply, state}

          {:ok, _} ->
            start_promoted_run(run_id, task, launch_opts)
            {:noreply, state}

          {:skipped, why} ->
            log_promotion_skipped(run_id, why)
            {:noreply, state}

          {:error, reason} ->
            state =
              log_admission_failure(
                state,
                Map.get(payload, :task_id) || run_id,
                reason
              )

            {:noreply, state}
        end
    end
  end

  defp handle_run_resumed(_event_type, envelope, state) do
    payload = unwrap_data(envelope)
    run_id = payload["run_id"] || payload[:run_id]

    if is_binary(run_id) and run_id != "" do
      RunControl.clear(run_id)
      resume_run(run_id, state)
    else
      {:noreply, state}
    end
  end

  defp resume_run(run_id, state) do
    case resume_state(run_id) do
      :resumable ->
        start_resumed_run(run_id, state)

      :unknown ->
        # A RunResumed for a run the projection does not know: the event log and the read
        # model disagree, which is never expected.
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: RunResumed for #{run_id}, which the projection does not know; not starting it"
        )

        {:noreply, state}

      why when why in [:paused, :terminal] ->
        # Boot replays every historical event: a RunResumed whose run has since been
        # paused again, cancelled or otherwise ended is history, not a command. Acting
        # on it would start an executor for a run that must not run.
        Logger.info(
          "ForemanServer.Workflow.Dispatcher: ignoring RunResumed for #{run_id}: the run is #{why}"
        )

        {:noreply, state}
    end
  end

  defp resume_state(run_id) do
    case ProjectionStore.run(run_id) do
      nil -> :unknown
      %{status: "paused"} -> :paused
      %{terminal?: false} -> :resumable
      %{terminal?: true} -> :terminal
    end
  end

  # A second start for a run whose executor is already running is refused by the supervisor
  # (`:already_started`, the registered name): the replayed log can resume a run twice, and
  # that is harmless. Any other failure leaves a resumed run without an executor and is loud.
  defp log_start_run_result(_run_id, {:ok, _pid}), do: :ok
  defp log_start_run_result(_run_id, {:ok, _pid, _info}), do: :ok

  defp log_start_run_result(run_id, {:error, {:already_started, _pid}}) do
    Logger.info(
      "ForemanServer.Workflow.Dispatcher: resumed run #{run_id} already has an executor"
    )
  end

  defp log_start_run_result(run_id, other) do
    Logger.warning(
      "ForemanServer.Workflow.Dispatcher: could not start the executor of resumed run #{run_id}: #{inspect(other)}"
    )
  end

  defp start_resumed_run(run_id, state) do
    case ProjectionStore.tasks_by_run_id(run_id) do
      [] ->
        Logger.warning("handle_run_resumed: no task found for run #{run_id}")
        {:noreply, state}

      [task | _] ->
        phase_specs = extract_phase_specs(task)
        project_id = Map.get(task, :project_id) || Map.get(task, "project_id")
        approval_id = Map.get(task, :approval_id) || Map.get(task, "approval_id")

        workflow_snapshot =
          Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

        admission_payload = %{
          run_id: run_id,
          task_id: Map.get(task, :task_id) || Map.get(task, "task_id"),
          project_id: project_id,
          approval_id: approval_id,
          workflow_snapshot: workflow_snapshot,
          phase_specs: phase_specs
        }

        resume_from = resume_from_index(run_id, phase_specs)

        case safe_run_admission_resume(admission_payload) do
          {:ok, :slot_queued} ->
            {:noreply, state}

          {:ok, :queued} ->
            {:noreply, state}

          {:ok, _} ->
            log_start_run_result(
              run_id,
              RunSupervisor.start_run(run_id, task, resume_from: resume_from)
            )

            {:noreply, state}

          {:error, {:missing_or_invalid, :project_id, _}} ->
            # A legacy run whose task names no project cannot be admitted to any project's queue.
            # Nothing is dispatched; the backstop sweep owns any slot it holds.
            Logger.warning(
              "handle_run_resumed: run #{run_id} has no resolvable project; not resumed " <>
                "(no slot acquired, the backstop sweep releases any it holds)"
            )

            {:noreply, state}

          {:error, reason} ->
            Logger.warning(
              "handle_run_resumed: admission failed for #{run_id}: #{inspect(reason)}"
            )

            {:noreply, state}
        end
    end
  end

  # How to launch a run the Dispatcher is about to hand to the supervisor: `:paused` and
  # `:terminal` mean do not launch it at all (a pause survives a restart; a cancelled, failed or
  # otherwise ended run is never relaunched), a keyword list is the resume option of a live run
  # a previous server started, and `[]` is a run with no stream yet, which starts fresh.
  @doc false
  @spec crash_resume_opts(String.t(), [map()]) :: keyword() | :paused | :terminal
  def crash_resume_opts(run_id, phase_specs) do
    case ProjectionStore.run(run_id) do
      %{status: "paused"} -> :paused
      %{terminal?: true} -> :terminal
      %{terminal?: false} -> [resume_from: resume_from_index(run_id, phase_specs)]
      _absent -> []
    end
  end

  # 0-based index of the first non-completed phase. Phase projection
  # `:index` is 1-based (`PhaseStarted.index :: pos_integer()`), so the
  # completed 0-based set is each completed phase's `index - 1`. An empty
  # phase list resumes at 0. When every phase in range is already
  # completed, the default must be `total` (out of range), not `0` —
  # `handle_cast({:advance_to, ...})`'s finalize branch (`run_executor.ex`)
  # only fires for an out-of-range `next_index`; falling back to `0` would
  # instead re-run the first phase of an already-finished run.
  defp resume_from_index(run_id, phase_specs) do
    completed_0based =
      run_id
      |> ProjectionStore.phases_for_run()
      |> Enum.filter(&(&1.status == "completed"))
      |> MapSet.new(&(&1.index - 1))

    total = length(phase_specs)
    Enum.find(0..(total - 1)//1, total, &(&1 not in completed_0based))
  end

  # Re-acquires the run's admission gates (project slot, and the per-DB
  # Beads lease when applicable) WITHOUT re-dispatching `run.start` — the
  # Run aggregate already re-entered a live state via `run.resume`/
  # `RunResumed`, and `RunAdmission.start/2` would reject a second
  # `run.start` against an existing run (`require_absent/2`). Same
  # best-effort exit shielding as `safe_run_admission_start/2`.
  defp safe_run_admission_resume(payload) do
    try do
      RunAdmission.resume(payload)
    catch
      :exit, exit_reason ->
        Logger.warning(
          "ForemanServer.Workflow.Dispatcher: RunAdmission.resume for #{inspect(Map.get(payload, :run_id))} exited: #{inspect(exit_reason)}"
        )

        {:error, {:run_admission_exit, exit_reason}}
    end
  end

  # A run promoted out of a queue (slot or Beads lease) is launched the way a dispatched one is:
  # a run a previous server started and whose phases have been completed resumes at its first
  # unfinished phase, a run with no stream yet starts fresh. The options are read BEFORE
  # admission, whose `run.start` is what creates the run's stream.
  defp start_promoted_run(run_id, task, []),
    do: ForemanServer.Workflow.RunSupervisor.start_run(run_id, task)

  defp start_promoted_run(run_id, task, resume_opts),
    do: ForemanServer.Workflow.RunSupervisor.start_run(run_id, task, resume_opts)

  defp log_promotion_skipped(run_id, why) do
    Logger.info(
      "ForemanServer.Workflow.Dispatcher: not launching promoted run #{run_id}: it is #{why}"
    )
  end

  @doc false
  def __resume_from_index_for_test__(run_id, phase_specs),
    do: resume_from_index(run_id, phase_specs)

  defp re_dispatch_promoted(task_id, run_id, state) do
    case ProjectionStore.task_projection(task_id) do
      nil ->
        {:noreply, state}

      task ->
        phase_specs = extract_phase_specs(task)
        project_id = Map.get(task, :project_id) || Map.get(task, "project_id")
        approval_id = Map.get(task, :approval_id) || Map.get(task, "approval_id")

        workflow_snapshot =
          Map.get(task, :workflow_snapshot) || Map.get(task, "workflow_snapshot") || %{}

        launch_opts = crash_resume_opts(run_id, phase_specs)

        result =
          if is_list(launch_opts) do
            safe_run_admission_start(project_id, %{
              run_id: run_id,
              task_id: task_id,
              project_id: project_id,
              approval_id: approval_id,
              workflow_snapshot: workflow_snapshot,
              phase_specs: phase_specs
            })
          else
            {:skipped, launch_opts}
          end

        case result do
          {:ok, :slot_queued} ->
            {:noreply, state}

          {:ok, :queued} ->
            {:noreply, state}

          {:ok, %{} = _run_started_event} ->
            start_promoted_run(run_id, task, launch_opts)
            {:noreply, state}

          {:ok, nil} ->
            # run.start was accepted but produced no new event (e.g. the
            # task was already started). Treat as admitted.
            start_promoted_run(run_id, task, launch_opts)
            {:noreply, state}

          {:skipped, why} ->
            log_promotion_skipped(run_id, why)
            {:noreply, state}

          {:error, reason} ->
            state = log_admission_failure(state, task_id, reason)

            Telemetry.run_dispatcher_admission_failed(
              task_id: task_id,
              reason: inspect(reason),
              reason_code: admission_reason_code(reason)
            )

            note_deferral(project_id, task_id, reason)

            {:noreply, state}
        end
    end
  end
end
