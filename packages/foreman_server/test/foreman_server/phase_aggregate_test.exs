defmodule ForemanServer.PhaseAggregateTest do
  use ExUnit.Case

  alias ForemanServer.Aggregate
  alias ForemanServer.Aggregates.Phase
  alias ForemanServer.Aggregates.Phase.State, as: PhaseState
  alias ForemanServer.CommandRouter
  alias ForemanServer.EventStore

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-phase-aggregate-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    Application.stop(:foreman_server)
    Application.put_env(:foreman_server, :event_log_path, Path.join(tmp_dir, "events.term.log"))

    on_exit(fn ->
      Application.stop(:foreman_server)
      Application.delete_env(:foreman_server, :event_log_path)
      File.rm_rf!(tmp_dir)
      Application.start(:foreman_server)
    end)

    assert :ok = Application.start(:foreman_server)
    :ok
  end

  test "phase.start appends PhaseStarted and state transitions to active" do
    run_id = "run-phase-start-#{System.unique_integer([:positive])}"
    phase_id = "developer"

    assert Phase.initial_state() ==
             %PhaseState{
               exists?: false,
               status: nil,
               attempt: 0,
               terminal?: nil,
               run_id: nil,
               phase_id: nil,
               started_at: nil,
               completed_at: nil,
               failed_at: nil,
               timed_out_at: nil,
               retried_at: nil,
               skipped_at: nil
             }

    assert {:ok, start_spec} =
             Phase.handle_command(Phase.initial_state(), %{
               type: "phase.start",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 started_at: "2026-08-01T00:00:00Z"
               }
             })

    assert {:ok, started_event} = EventStore.append(start_spec)
    started_state = Phase.apply_event(Phase.initial_state(), started_event)

    assert started_state.exists?
    assert started_state.status == "in_progress"
    refute started_state.terminal?
    assert started_state.run_id == run_id
    assert started_state.phase_id == phase_id
    assert started_state.started_at == "2026-08-01T00:00:00Z"

    # Caller-supplied keys outside the struct are dropped from aggregate state.
    started_state_after_merge =
      Phase.apply_event(Phase.initial_state(), %{
        started_event
        | payload: Map.put(started_event.payload, :injected_at, "should-be-dropped")
      })

    assert started_state_after_merge.started_at == "2026-08-01T00:00:00Z"
    refute Map.has_key?(started_state_after_merge, :injected_at)
  end

  test "phase.complete appends PhaseCompleted and state becomes terminal" do
    run_id = "run-phase-complete-#{System.unique_integer([:positive])}"
    phase_id = "developer"

    started_state = start_phase!(run_id, phase_id)

    assert {:ok, complete_spec} =
             Phase.handle_command(started_state, %{
               type: "phase.complete",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 completed_at: "2026-08-01T00:05:00Z"
               }
             })

    assert {:ok, completed_event} = EventStore.append(complete_spec)
    completed_state = Phase.apply_event(started_state, completed_event)

    assert completed_state.status == "completed"
    assert completed_state.terminal?
    assert completed_state.completed_at == "2026-08-01T00:05:00Z"

    # Replay through EventStore.all/0 matches the in-memory fold.
    assert fold_events_for("phase:#{run_id}:#{phase_id}") == completed_state

    # A second phase.complete on the terminal state is rejected.
    assert {:error, :phase_terminal} =
             Phase.handle_command(completed_state, %{
               type: "phase.complete",
               payload: %{run_id: run_id, phase_id: phase_id}
             })
  end

  test "concurrent phase.complete race: CommandRouter.handle/1 exercises bounded retry on :wrong_expected_version" do
    run_id = "run-phase-race-#{System.unique_integer([:positive])}"
    phase_id = "developer"
    command_id_a = "cmd-race-a-#{System.unique_integer([:positive])}"
    command_id_b = "cmd-race-b-#{System.unique_integer([:positive])}"
    stream_id = "phase:#{run_id}:#{phase_id}"

    # Seed the stream so both racing actors observe a non-terminal PhaseStarted.
    _started_state = start_phase!(run_id, phase_id)

    # Suspend the EventStore so both stream/1 reads from the two racing
    # actors are queued at the same time — they must each read version 1
    # before either append lands. Then resume the GenServer so both
    # decisions race against the actual append pipeline.
    event_store = Process.whereis(EventStore)
    assert is_pid(event_store)
    :sys.suspend(event_store)

    results =
      try do
        task_a =
          Task.async(fn ->
            CommandRouter.handle(%{
              command_id: command_id_a,
              command_type: "phase.complete",
              payload: %{
                run_id: run_id,
                phase_id: phase_id,
                completed_at: "2026-08-01T00:05:00Z"
              }
            })
          end)

        task_b =
          Task.async(fn ->
            CommandRouter.handle(%{
              command_id: command_id_b,
              command_type: "phase.complete",
              payload: %{
                run_id: run_id,
                phase_id: phase_id,
                completed_at: "2026-08-01T00:05:10Z"
              }
            })
          end)

        # Wait until both :stream calls for OUR stream_id are queued at the
        # suspended EventStore. Counting just the stream_id-specific reads
        # (rather than message_queue_len) avoids false-positives from other
        # concurrent producers (Scheduler/PrMonitor/Overwatch) that issue
        # unrelated EventStore calls while the store is suspended.
        wait_for_stream_reads(event_store, stream_id, 2, 1_000)

        :sys.resume(event_store)

        [Task.await(task_a, 5_000), Task.await(task_b, 5_000)]
      after
        # CRITICAL: always resume so an assertion failure cannot strand the
        # EventStore GenServer for the rest of the suite.
        safe_resume(event_store)
      end

    # Exactly one actor wins the append; the other gets the logical rejection
    # produced by CommandRouter.handle/1's bounded retry re-running the
    # command_event/2 pipeline after observing :wrong_expected_version.
    outcomes =
      results
      |> Enum.map(fn
        {:ok, %{event: %{event_type: "PhaseCompleted"} = event}} -> {:won, event}
        {:error, :phase_terminal} -> {:lost, :phase_terminal}
        other -> {:unexpected, other}
      end)

    assert Enum.count(outcomes, &match?({:won, _}, &1)) == 1,
           "expected exactly one PhaseCompleted winner, got: #{inspect(outcomes)}"

    assert Enum.count(outcomes, &match?({:lost, _}, &1)) == 1,
           "expected exactly one :phase_terminal loser, got: #{inspect(outcomes)}"

    assert Enum.all?(outcomes, &(match?({:won, _}, &1) or match?({:lost, _}, &1))),
           "unexpected outcome shape: #{inspect(outcomes)}"

    # Stream state is stable: exactly one PhaseCompleted event total despite
    # two concurrent dispatch attempts that both passed initial validation.
    completed_events =
      EventStore.stream(stream_id)
      |> Enum.filter(fn e -> e.event_type == "PhaseCompleted" end)

    assert length(completed_events) == 1
  end

  test "phase.fail appends PhaseFailed and state is terminal" do
    run_id = "run-phase-fail-#{System.unique_integer([:positive])}"
    phase_id = "qa"

    started_state = start_phase!(run_id, phase_id)

    assert {:ok, fail_spec} =
             Phase.handle_command(started_state, %{
               type: "phase.fail",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 failed_at: "2026-08-01T00:06:00Z"
               }
             })

    assert {:ok, failed_event} = EventStore.append(fail_spec)
    failed_state = Phase.apply_event(started_state, failed_event)

    assert failed_state.status == "failed"
    assert failed_state.terminal?
    assert failed_state.failed_at == "2026-08-01T00:06:00Z"

    # Subsequent commands on a failed phase are rejected (non-retry guards).
    assert {:error, :phase_terminal} =
             Phase.handle_command(failed_state, %{
               type: "phase.complete",
               payload: %{run_id: run_id, phase_id: phase_id}
             })

    # phase.retry is allowed on a failed phase.
    assert {:ok, retry_spec} =
             Phase.handle_command(failed_state, %{
               type: "phase.retry",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 retried_at: "2026-08-01T00:06:30Z"
               }
             })

    assert {:ok, retried_event} = EventStore.append(retry_spec)
    retried_state = Phase.apply_event(failed_state, retried_event)

    assert retried_state.status == "retrying"
    refute retried_state.terminal?
    assert retried_state.attempt == 1
  end

  test "phase.skip appends PhaseSkipped and state is terminal" do
    run_id = "run-phase-skip-#{System.unique_integer([:positive])}"
    phase_id = "review"

    started_state = start_phase!(run_id, phase_id)

    assert {:ok, skip_spec} =
             Phase.handle_command(started_state, %{
               type: "phase.skip",
               payload: %{
                 run_id: run_id,
                 phase_id: phase_id,
                 skipped_at: "2026-08-01T00:07:00Z"
               }
             })

    assert {:ok, skipped_event} = EventStore.append(skip_spec)
    skipped_state = Phase.apply_event(started_state, skipped_event)

    assert skipped_state.status == "skipped"
    assert skipped_state.terminal?
    assert skipped_state.skipped_at == "2026-08-01T00:07:00Z"

    # A skipped phase rejects further transitions (terminal).
    assert {:error, :phase_terminal} =
             Phase.handle_command(skipped_state, %{
               type: "phase.fail",
               payload: %{run_id: run_id, phase_id: phase_id}
             })
  end

  test "phase.handle_command/2 rejects commands missing required keys" do
    # Missing run_id.
    assert {:error, {:missing_or_invalid, :run_id}} =
             Phase.handle_command(Phase.initial_state(), %{
               type: "phase.start",
               payload: %{phase_id: "developer"}
             })

    # Missing phase_id.
    assert {:error, {:missing_or_invalid, :phase_id}} =
             Phase.handle_command(Phase.initial_state(), %{
               type: "phase.start",
               payload: %{run_id: "run-1"}
             })

    # phase.complete on un-started phase returns :phase_not_started.
    assert {:error, :phase_not_started} =
             Phase.handle_command(Phase.initial_state(), %{
               type: "phase.complete",
               payload: %{run_id: "run-1", phase_id: "developer"}
             })

    # Double-start rejected via require_absent/1 → :phase_already_started.
    run_id = "run-phase-double-#{System.unique_integer([:positive])}"
    phase_id = "developer"
    started_state = start_phase!(run_id, phase_id)

    # The aggregate-specific error is :phase_already_started (require_absent).
    assert {:error, :phase_already_started} =
             Phase.handle_command(started_state, %{
               type: "phase.start",
               payload: %{run_id: run_id, phase_id: phase_id}
             })

    # Unhandled command type returns :unhandled.
    assert :unhandled =
             Phase.handle_command(Phase.initial_state(), %{
               type: "phase.unknown",
               payload: %{run_id: run_id, phase_id: phase_id}
             })
  end

  test "phase aggregate restores typed state via Aggregate.load/2 after start + fail sequence" do
    run_id = "run-phase-restart-#{System.unique_integer([:positive])}"
    phase_id = "developer"

    _started_state = start_phase!(run_id, phase_id)

    {:ok, fail_spec} =
      Phase.handle_command(_started_state, %{
        type: "phase.fail",
        payload: %{run_id: run_id, phase_id: phase_id, failed_at: "2026-08-01T00:09:00Z"}
      })

    assert {:ok, _failed_event} = EventStore.append(fail_spec)

    {restored_state, _count} = Aggregate.load(Phase, "phase:#{run_id}:#{phase_id}")
    assert match?(%PhaseState{}, restored_state)
    assert restored_state.exists?
    assert restored_state.status == "failed"
    assert restored_state.terminal?
    assert restored_state.run_id == run_id
    assert restored_state.phase_id == phase_id
    assert restored_state.failed_at == "2026-08-01T00:09:00Z"
    # Defaults for the struct's remaining fields stay nil.
    assert restored_state.completed_at == nil
    assert restored_state.timed_out_at == nil
    assert restored_state.retried_at == nil
    assert restored_state.skipped_at == nil
  end

  defp start_phase!(run_id, phase_id) do
    {:ok, start_spec} =
      Phase.handle_command(Phase.initial_state(), %{
        type: "phase.start",
        payload: %{run_id: run_id, phase_id: phase_id, started_at: "2026-08-01T00:00:00Z"}
      })

    {:ok, started_event} = EventStore.append(start_spec)
    Phase.apply_event(Phase.initial_state(), started_event)
  end

  defp fold_events_for("phase:" <> _ = stream) do
    EventStore.all()
    |> Enum.filter(fn event -> event.stream_id == stream end)
    |> Enum.sort_by(& &1.stream_version)
    |> Enum.reduce(Phase.initial_state(), fn event, state ->
      Phase.apply_event(state, event)
    end)
  end

  # Poll the suspended EventStore's mailbox until at least `expected` calls
  # are queued for OUR stream_id. Counting stream_id-specific reads (rather
  # than message_queue_len) avoids false-positives from other concurrent
  # producers (Scheduler/PrMonitor/Overwatch) that issue unrelated EventStore
  # calls while the store is suspended.
  defp wait_for_stream_reads(pid, stream_id, expected, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_stream_reads(pid, stream_id, expected, deadline)
  end

  defp do_wait_for_stream_reads(pid, stream_id, expected, deadline) do
    queued =
      case Process.info(pid, :messages) do
        {:messages, msgs} ->
          count_stream_reads(msgs, stream_id)

        _ ->
          0
      end

    cond do
      queued >= expected ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "EventStore did not accumulate #{expected} :stream reads for #{stream_id} within timeout (saw #{queued})"
        )

      true ->
        Process.sleep(5)
        do_wait_for_stream_reads(pid, stream_id, expected, deadline)
    end
  end

  defp count_stream_reads(messages, stream_id) do
    Enum.count(messages, fn
      {:"$gen_call", _from, {:stream, ^stream_id}} -> true
      _ -> false
    end)
  end

  # Resume the EventStore GenServer, swallowing the exit signal that
  # :sys.resume sends when the GenServer was never actually suspended. This
  # lets the race test's try/after guarantee the store is always restored.
  defp safe_resume(pid) do
    try do
      :sys.resume(pid)
    catch
      :exit, _ -> :ok
    end
  end
end
