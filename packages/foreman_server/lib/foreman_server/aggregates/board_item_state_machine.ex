defmodule ForemanServer.Aggregates.BoardItemStateMachine do
  @moduledoc """
  Board item aggregate: validates the authoritative board lifecycle transitions
  and replays board item events into a typed state struct.
  The supported statuses are `backlog`, `in_progress`, `in_review`, `done`,
  and `blocked`; valid transitions are `backlog -> in_progress`,
  `in_progress -> in_review`, `in_review -> done`, and `backlog -> blocked -> backlog`.
  """
  @behaviour ForemanServer.Aggregate

  alias ForemanServer.Aggregate

  defmodule State do
    @moduledoc false
    defstruct [:exists?, :status, :item_id, :previous_status, :updated_at]
  end

  @impl true
  def initial_state do
    %State{
      exists?: false,
      status: nil,
      item_id: nil,
      previous_status: nil,
      updated_at: nil
    }
  end

  @impl true
  def apply_event(%State{} = state, event) do
    payload = Aggregate.event_payload(event)

    case Aggregate.event_type(event) do
      "BoardItemTransitioned" ->
        %State{
          state
          | exists?: true,
            status: Aggregate.get(payload, :to),
            item_id: Aggregate.get(payload, :item_id),
            previous_status: Aggregate.get(payload, :from),
            updated_at: Aggregate.get(payload, :updated_at)
        }

      _ ->
        state
    end
  end

  @impl true
  def handle_command(state, %{type: "board_item.start", payload: payload}) do
    with {:ok, item_id} <- Aggregate.required_binary(Aggregate.get(payload, :item_id), :item_id),
         {:ok, to} <-
           Aggregate.required_binary(Aggregate.get(payload, :to, "backlog"), :to) do
      updated_at = Aggregate.get(payload, :updated_at)
      from = state.status || "backlog"

      cond do
        from == "done" ->
          {:error, :invalid_transition}

        state.exists? == false and to == "backlog" ->
          {:ok, board_event(item_id, from, to, updated_at)}

        true ->
          with :ok <- require_transition_ok(from, to) do
            {:ok, board_event(item_id, from, to, updated_at)}
          end
      end
    end
  end

  def handle_command(state, %{type: "board_item.transition", payload: payload}) do
    with {:ok, item_id} <- Aggregate.required_binary(Aggregate.get(payload, :item_id), :item_id),
         {:ok, to} <- Aggregate.required_binary(Aggregate.get(payload, :to), :to) do
      updated_at = Aggregate.get(payload, :updated_at)
      from = state.status || "backlog"

      cond do
        from == "done" ->
          {:error, :invalid_transition}

        true ->
          with :ok <- require_transition_ok(from, to) do
            {:ok, board_event(item_id, from, to, updated_at)}
          end
      end
    end
  end

  def handle_command(_state, _command), do: :unhandled

  defp valid_transition?("backlog", "in_progress"), do: true
  defp valid_transition?("in_progress", "in_review"), do: true
  defp valid_transition?("in_review", "done"), do: true
  defp valid_transition?("backlog", "blocked"), do: true
  defp valid_transition?("blocked", "backlog"), do: true
  defp valid_transition?(_from, _to), do: false

  defp require_transition_ok(from, to) do
    if valid_transition?(from, to), do: :ok, else: {:error, :invalid_transition}
  end

  defp board_event(item_id, from, to, updated_at) do
    aggregate_event(item_id, to, updated_at)
    |> Map.put(:payload, %{
      item_id: item_id,
      from: from,
      to: to,
      previous_status: from,
      updated_at: updated_at
    })
  end

  defp aggregate_event(item_id, to, updated_at) do
    %{
      stream_id: "board_item:#{item_id}",
      event_type: "BoardItemTransitioned",
      payload: %{
        item_id: item_id,
        from: nil,
        to: to,
        previous_status: nil,
        updated_at: updated_at
      }
    }
  end
end
