defmodule ForemanServer.Aggregates.PlanningFlow do
  @moduledoc """
  Planning flow aggregate: validates planning lifecycle commands and replays planning
  events into a typed state struct. The state keeps `commands` and `traces` so replay
  preserves the legacy plain-map observable state without rewriting `phases`.
  """
  @behaviour ForemanServer.Aggregate

  alias ForemanServer.Aggregate

  defmodule State do
    @moduledoc false
    defstruct exists?: false,
              completed?: false,
              prd_id: nil,
              trd_id: nil,
              phases: [],
              started_at: nil,
              completed_at: nil,
              commands: [],
              traces: %{}
  end

  @impl true
  def initial_state, do: %State{exists?: false, phases: []}

  @impl true
  def apply_event(%State{} = state, event) do
    payload = Aggregate.event_payload(event)

    case Aggregate.event_type(event) do
      "PlanningFlowStarted" ->
        %State{
          state
          | exists?: true,
            completed?: false,
            prd_id: Aggregate.get(payload, :prd_id),
            trd_id: Aggregate.get(payload, :trd_id),
            phases: started_phases(payload),
            started_at: started_at(payload),
            completed_at: nil
        }

      "PlanningFlowCommand" ->
        %State{state | commands: state.commands ++ [payload]}

      type
      when type in ["PlanningTraceLinked", "PlanningFlowTraceAppended", "PlanningTraceAppended"] ->
        %State{state | traces: put_trace(state.traces, payload)}

      "PlanningFlowCompleted" ->
        %State{state | exists?: true, completed?: true, completed_at: completed_at(payload)}

      _ ->
        state
    end
  end

  @impl true
  def handle_command(state, %{type: "planning.start", payload: payload}) do
    with {:ok, flow_id} <- flow_id(payload),
         :ok <- require_absent(state) do
      {:ok, started_event(flow_id, payload)}
    end
  end

  def handle_command(state, %{type: "PlanningFlowCommand", payload: payload}) do
    with {:ok, flow_id} <- flow_id(payload),
         :ok <- require_absent(state) do
      {:ok, started_event(flow_id, payload)}
    end
  end

  def handle_command(state, %{type: "plan.prd", payload: payload}) do
    with {:ok, prd_id} <- Aggregate.required_binary(Aggregate.get(payload, :prd_id), :prd_id),
         {:ok, flow_id} <- flow_id(payload),
         :ok <- require_absent(state) do
      {:ok,
       started_event(
         flow_id,
         payload
         |> Map.put(:flow_id, flow_id)
         |> Map.put(:prd_id, prd_id)
       )}
    end
  end

  def handle_command(state, %{type: "plan.trd", payload: payload}) do
    with {:ok, trd_id} <- Aggregate.required_binary(Aggregate.get(payload, :trd_id), :trd_id),
         {:ok, flow_id} <- flow_id(payload),
         :ok <- require_absent(state) do
      {:ok,
       started_event(
         flow_id,
         payload
         |> Map.put(:flow_id, flow_id)
         |> Map.put(:trd_id, trd_id)
       )}
    end
  end

  def handle_command(state, %{type: "planning.command", payload: payload}) do
    with {:ok, flow_id} <- flow_id(payload),
         :ok <- require_active(state) do
      {:ok, command_event(flow_id, payload)}
    end
  end

  def handle_command(state, %{type: "plan.phase.start", payload: payload}) do
    with {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         {:ok, flow_id} <- flow_id(payload),
         :ok <- require_active(state) do
      {:ok,
       command_event(
         flow_id,
         payload |> Map.put(:flow_id, flow_id) |> Map.put(:phase_id, phase_id)
       )}
    end
  end

  def handle_command(state, %{type: "plan.phase.complete", payload: payload}) do
    with {:ok, phase_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :phase_id), :phase_id),
         {:ok, flow_id} <- flow_id(payload),
         :ok <- require_active(state) do
      {:ok,
       command_event(
         flow_id,
         payload |> Map.put(:flow_id, flow_id) |> Map.put(:phase_id, phase_id)
       )}
    end
  end

  def handle_command(state, %{type: "planning.trace.link", payload: payload}) do
    with {:ok, flow_id} <- flow_id(payload),
         :ok <- require_active(state) do
      {:ok,
       %{
         stream_id: "planning:#{escape(flow_id)}",
         event_type: "PlanningTraceLinked",
         payload: Map.put(payload, :flow_id, flow_id)
       }}
    end
  end

  def handle_command(state, %{type: type, payload: payload})
      when type in ["planning.complete", "plan.flow.complete"] do
    with {:ok, flow_id} <- flow_id(payload),
         :ok <- require_active(state) do
      {:ok, completed_event(flow_id, payload)}
    end
  end

  def handle_command(_state, _command), do: :unhandled

  defp started_event(flow_id, payload) do
    %{
      stream_id: "planning:#{escape(flow_id)}",
      event_type: "PlanningFlowStarted",
      payload: Map.put(payload, :flow_id, flow_id)
    }
  end

  defp command_event(flow_id, payload) do
    %{
      stream_id: "planning:#{escape(flow_id)}",
      event_type: "PlanningFlowCommand",
      payload: Map.put(payload, :flow_id, flow_id)
    }
  end

  defp completed_event(flow_id, payload) do
    %{
      stream_id: "planning:#{escape(flow_id)}",
      event_type: "PlanningFlowCompleted",
      payload: Map.put(payload, :flow_id, flow_id)
    }
  end

  defp flow_id(payload) do
    payload
    |> first_present([:flow_id, :run_id, :planning_run_id, :command_id])
    |> Aggregate.required_binary(:flow_id)
  end

  defp first_present(payload, keys) do
    Enum.find_value(keys, &Aggregate.get(payload, &1))
  end

  defp started_phases(payload), do: Aggregate.get(payload, :phases, [])

  defp put_trace(traces, payload) do
    case Aggregate.get(payload, :traceability_key) || Aggregate.get(payload, :phase_id) do
      trace_id when is_binary(trace_id) and trace_id != "" ->
        Map.put(traces, trace_id, payload)

      _ ->
        traces
    end
  end

  defp started_at(payload), do: Aggregate.get(payload, :started_at)

  defp completed_at(payload), do: Aggregate.get(payload, :completed_at)

  defp require_absent(%State{exists?: true}), do: {:error, :planning_flow_already_started}
  defp require_absent(%State{}), do: :ok

  defp require_active(%State{exists?: false}), do: {:error, :planning_flow_not_started}
  defp require_active(%State{completed?: true}), do: {:error, :planning_flow_completed}
  defp require_active(%State{}), do: :ok

  defp escape(value), do: String.replace(value, ":", "%3A")
end
