defmodule ForemanServer.Aggregates.Phase do
  @moduledoc """
  Phase aggregate: validates per-run phase state transitions and replays phase events
  into a typed state struct while preserving the string status vocabulary used by
  projections (`"in_progress"`, `"completed"`, `"failed"`, `"timed_out"`,
  `"retrying"`, `"skipped"`).
  """
  @behaviour ForemanServer.Aggregate

  alias ForemanServer.Aggregate

  defmodule State do
    @moduledoc false
    defstruct [
      :exists?,
      :status,
      :attempt,
      :terminal?,
      :run_id,
      :phase_id,
      :started_at,
      :completed_at,
      :failed_at,
      :timed_out_at,
      :retried_at,
      :skipped_at
    ]
  end

  @impl true
  def initial_state, do: %State{exists?: false, status: nil, attempt: 0}

  @impl true
  def apply_event(%State{} = state, event) do
    payload = Aggregate.event_payload(event)

    case Aggregate.event_type(event) do
      "PhaseStarted" ->
        %State{
          state
          | exists?: true,
            status: "in_progress",
            run_id: Aggregate.get(payload, :run_id),
            phase_id: Aggregate.get(payload, :phase_id),
            started_at: Map.get(payload, :started_at)
        }

      "PhaseCompleted" ->
        %State{
          state
          | status: "completed",
            terminal?: true,
            completed_at: Map.get(payload, :completed_at)
        }

      "PhaseFailed" ->
        %State{
          state
          | status: "failed",
            terminal?: true,
            failed_at: Map.get(payload, :failed_at)
        }

      "PhaseTimedOut" ->
        %State{
          state
          | status: "timed_out",
            terminal?: true,
            timed_out_at: Map.get(payload, :timed_out_at)
        }

      "PhaseRetried" ->
        %State{
          state
          | exists?: true,
            attempt: state.attempt + 1,
            status: "retrying",
            terminal?: false,
            retried_at: Map.get(payload, :retried_at)
        }

      "PhaseSkipped" ->
        %State{
          state
          | status: "skipped",
            terminal?: true,
            skipped_at: Map.get(payload, :skipped_at)
        }

      _ ->
        state
    end
  end

  @impl true
  def handle_command(state, %{type: "phase.start", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_absent(state),
         :ok <- reject_terminal(state) do
      {:ok, phase_event(run_id, phase_id, "PhaseStarted", payload)}
    end
  end

  def handle_command(state, %{type: "phase.complete", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_started(state, "phase.complete"),
         :ok <- reject_terminal_for_non_retry(state, "phase.complete") do
      {:ok, phase_event(run_id, phase_id, "PhaseCompleted", payload)}
    end
  end

  def handle_command(state, %{type: "phase.fail", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_started(state, "phase.fail"),
         :ok <- reject_terminal_for_non_retry(state, "phase.fail") do
      {:ok, phase_event(run_id, phase_id, "PhaseFailed", payload)}
    end
  end

  def handle_command(state, %{type: "phase.timeout", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_started(state, "phase.timeout"),
         :ok <- reject_terminal_for_non_retry(state, "phase.timeout") do
      {:ok, phase_event(run_id, phase_id, "PhaseTimedOut", payload)}
    end
  end

  def handle_command(state, %{type: "phase.retry", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_started(state, "phase.retry"),
         :ok <- reject_terminal_for_non_retry(state, "phase.retry") do
      {:ok, phase_event(run_id, phase_id, "PhaseRetried", payload)}
    end
  end

  def handle_command(state, %{type: "phase.skip", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_started(state, "phase.skip"),
         :ok <- reject_terminal_for_non_retry(state, "phase.skip") do
      {:ok, phase_event(run_id, phase_id, "PhaseSkipped", payload)}
    end
  end

  def handle_command(_state, _command), do: :unhandled

  defp phase_event(run_id, phase_id, event_type, payload) do
    %{
      stream_id: "phase:#{run_id}:#{phase_id}",
      event_type: event_type,
      payload: Map.merge(payload, %{run_id: run_id, phase_id: phase_id})
    }
  end

  defp require_absent(%State{exists?: true}), do: {:error, :phase_already_started}
  defp require_absent(%State{}), do: :ok

  defp require_started(%State{exists?: true}, _type), do: :ok
  defp require_started(%State{}, _type), do: {:error, :phase_not_started}

  defp reject_terminal(%State{terminal?: true}), do: {:error, :phase_terminal}
  defp reject_terminal(%State{}), do: :ok

  defp reject_terminal_for_non_retry(%State{status: status}, "phase.retry")
       when status in ["failed", "timed_out", "retrying"],
       do: :ok

  defp reject_terminal_for_non_retry(%State{}, "phase.retry"), do: {:error, :phase_not_retryable}
  defp reject_terminal_for_non_retry(state, _type), do: reject_terminal(state)
end
