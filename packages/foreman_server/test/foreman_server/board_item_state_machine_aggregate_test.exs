defmodule ForemanServer.BoardItemStateMachineAggregateTest do
  use ExUnit.Case

  alias ForemanServer.{Aggregate, EventStore}
  alias ForemanServer.Aggregates.BoardItemStateMachine
  alias ForemanServer.Aggregates.BoardItemStateMachine.State, as: BoardItemState

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "foreman-board-item-aggregate-test-#{System.unique_integer([:positive])}"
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

  test "initial state uses typed struct defaults" do
    assert BoardItemStateMachine.initial_state() ==
             %BoardItemState{
               exists?: false,
               status: nil,
               item_id: nil,
               previous_status: nil,
               updated_at: nil
             }
  end

  test "valid transitions move a board item through backlog, in_progress, in_review, and done" do
    item_id = "board-item-lifecycle"

    assert {:ok, start_spec} =
             BoardItemStateMachine.handle_command(BoardItemStateMachine.initial_state(), %{
               type: "board_item.start",
               payload: %{item_id: item_id, updated_at: "2026-08-01T00:00:00Z"}
             })

    assert start_spec.payload.from == "backlog"
    assert start_spec.payload.to == "backlog"
    assert {:ok, start_event} = EventStore.append(start_spec)

    backlog_state =
      BoardItemStateMachine.apply_event(BoardItemStateMachine.initial_state(), start_event)

    assert backlog_state ==
             %BoardItemState{
               exists?: true,
               status: "backlog",
               item_id: item_id,
               previous_status: nil,
               updated_at: "2026-08-01T00:00:00Z"
             }

    assert {:ok, in_progress_spec} =
             BoardItemStateMachine.handle_command(backlog_state, %{
               type: "board_item.transition",
               payload: %{item_id: item_id, to: "in_progress", updated_at: "2026-08-01T00:01:00Z"}
             })

    assert {:ok, in_progress_event} = EventStore.append(in_progress_spec)
    in_progress_state = BoardItemStateMachine.apply_event(backlog_state, in_progress_event)

    assert in_progress_state.status == "in_progress"
    assert in_progress_state.previous_status == "backlog"
    assert in_progress_state.updated_at == "2026-08-01T00:01:00Z"

    assert {:ok, in_review_spec} =
             BoardItemStateMachine.handle_command(in_progress_state, %{
               type: "board_item.transition",
               payload: %{item_id: item_id, to: "in_review", updated_at: "2026-08-01T00:02:00Z"}
             })

    assert {:ok, in_review_event} = EventStore.append(in_review_spec)
    in_review_state = BoardItemStateMachine.apply_event(in_progress_state, in_review_event)

    assert in_review_state.status == "in_review"
    assert in_review_state.previous_status == "in_progress"
    assert in_review_state.updated_at == "2026-08-01T00:02:00Z"

    assert {:ok, done_spec} =
             BoardItemStateMachine.handle_command(in_review_state, %{
               type: "board_item.transition",
               payload: %{item_id: item_id, to: "done", updated_at: "2026-08-01T00:03:00Z"}
             })

    assert {:ok, done_event} = EventStore.append(done_spec)
    done_state = BoardItemStateMachine.apply_event(in_review_state, done_event)

    assert done_state.status == "done"
    assert done_state.previous_status == "in_review"
    assert done_state.updated_at == "2026-08-01T00:03:00Z"
  end

  test "done is terminal and rejects further commands" do
    done_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{
            item_id: "board-item-terminal",
            from: "backlog",
            to: "backlog",
            updated_at: nil
          }
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{
            item_id: "board-item-terminal",
            from: "backlog",
            to: "in_progress",
            updated_at: nil
          }
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{
            item_id: "board-item-terminal",
            from: "in_progress",
            to: "in_review",
            updated_at: nil
          }
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{
            item_id: "board-item-terminal",
            from: "in_review",
            to: "done",
            updated_at: nil
          }
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(done_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-terminal", to: "blocked"}
             })
  end

  test "invalid transitions are rejected" do
    backlog_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid", from: "backlog", to: "backlog"}
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(backlog_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-invalid", to: "done"}
             })

    in_progress_state =
      Aggregate.fold(BoardItemStateMachine, [
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid-2", from: "backlog", to: "backlog"}
        },
        %{
          type: "BoardItemTransitioned",
          payload: %{item_id: "board-item-invalid-2", from: "backlog", to: "in_progress"}
        }
      ])

    assert {:error, :invalid_transition} =
             BoardItemStateMachine.handle_command(in_progress_state, %{
               type: "board_item.transition",
               payload: %{item_id: "board-item-invalid-2", to: "backlog"}
             })
  end

  test "aggregate load replays persisted board item transition events into typed state" do
    item_id = "test-replay-1"
    stream_id = "board_item:#{item_id}"

    assert {:ok, start_spec} =
             BoardItemStateMachine.handle_command(BoardItemStateMachine.initial_state(), %{
               type: "board_item.start",
               payload: %{item_id: item_id, updated_at: "2026-08-01T00:00:00Z"}
             })

    assert start_spec.payload.from == "backlog"
    assert start_spec.payload.to == "backlog"
    assert {:ok, _start_event} = EventStore.append(start_spec)
    started_state = Aggregate.fold(BoardItemStateMachine, EventStore.stream(stream_id))

    assert {:ok, transition_spec} =
             BoardItemStateMachine.handle_command(started_state, %{
               type: "board_item.transition",
               payload: %{item_id: item_id, to: "in_progress", updated_at: "2026-08-01T00:05:00Z"}
             })

    assert {:ok, _transition_event} = EventStore.append(transition_spec)
    {state, version} = Aggregate.load(BoardItemStateMachine, stream_id)

    assert state ==
             %BoardItemState{
               exists?: true,
               status: "in_progress",
               item_id: item_id,
               previous_status: "backlog",
               updated_at: "2026-08-01T00:05:00Z"
             }

    assert version == 2
  end

  test "previous_status is derived from prior stream state, not caller-controlled payload" do
    item_id = "board-item-prev-status-defense"
    stream_id = "board_item:#{item_id}"

    {:ok, start_spec} =
      BoardItemStateMachine.handle_command(BoardItemStateMachine.initial_state(), %{
        type: "board_item.start",
        payload: %{item_id: item_id, to: "backlog", updated_at: "2026-08-01T00:00:00Z"}
      })

    assert {:ok, _start_event} = EventStore.append(start_spec)

    after_start = Aggregate.fold(BoardItemStateMachine, EventStore.stream(stream_id))
    assert after_start.status == "backlog"
    assert after_start.previous_status == nil

    # Caller lies: claims `from: "in_review"` in payload while stream is actually at "backlog".
    # apply_event must still derive previous_status from state.status (the truthful prior state),
    # not from the caller-supplied `from` field.
    forged = %{
      type: "BoardItemTransitioned",
      payload: %{
        item_id: item_id,
        from: "in_review",
        to: "in_progress",
        updated_at: "2026-08-01T00:01:00Z"
      }
    }

    next = BoardItemStateMachine.apply_event(after_start, forged)

    assert next.status == "in_progress"

    assert next.previous_status == "backlog",
           "previous_status must come from state.status, not payload.from"
  end
end
