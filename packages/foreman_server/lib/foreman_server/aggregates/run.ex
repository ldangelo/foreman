defmodule ForemanServer.Aggregates.Run do
  @moduledoc """
  Run aggregate: validates run lifecycle commands and replays run lifecycle events
  into a typed state struct.

  `run.complete` on a terminal run emits `RunAlreadyCompleted` as an idempotent
  no-op marker so callers can observe the repeated completion attempt while replay
  leaves the typed state unchanged.
  """
  @behaviour ForemanServer.Aggregate

  alias ForemanServer.Aggregate

  defmodule State do
    @moduledoc false
    defstruct [
      :exists?,
      :project_id,
      :phase_id,
      :run_id,
      :status,
      :terminal?,
      :attempt,
      :started_at,
      :completed_at,
      :failed_at,
      :cancelled_at,
      :last_event_version
    ]
  end

  @impl true
  def initial_state, do: %State{exists?: false}

  @impl true
  def apply_event(%State{} = state, event) do
    payload = Aggregate.event_payload(event)

    case Aggregate.event_type(event) do
      "RunStarted" ->
        %State{
          state
          | exists?: true,
            project_id: Aggregate.get(payload, :project_id),
            phase_id: Aggregate.get(payload, :phase_id),
            run_id: Aggregate.get(payload, :run_id),
            status: "in_progress",
            terminal?: false,
            attempt: next_attempt(state.attempt),
            started_at: Map.get(payload, :started_at)
        }

      "RunCompleted" ->
        %State{
          state
          | status: "completed",
            terminal?: true,
            completed_at: Map.get(payload, :completed_at)
        }

      "RunFailed" ->
        %State{
          state
          | status: "failed",
            terminal?: true,
            failed_at: Map.get(payload, :failed_at)
        }

      "RunCancelled" ->
        %State{
          state
          | status: "cancelled",
            terminal?: true,
            cancelled_at: Map.get(payload, :cancelled_at)
        }

      "RunBlocked" ->
        %State{
          state
          | status: "blocked",
            terminal?: true
        }

      "RunDeleted" ->
        %State{
          state
          | status: "deleted",
            terminal?: true
        }

      type
      when type in ["RunUpdated", "PrUpdated", "PrReady", "PrRetargeted", "PrReset", "PrMerged"] ->
        state

      "RunAlreadyCompleted" ->
        state

      _ ->
        state
    end
  end

  @impl true
  def handle_command(state, %{type: "run.start", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, project_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :project_id), :project_id),
         :ok <- validate_optional_binary(Aggregate.get(payload, :phase_id), :phase_id),
         :ok <- require_absent(state, run_id) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunStarted",
         payload:
           payload
           |> Map.put(:run_id, run_id)
           |> Map.put(:project_id, project_id)
           |> Map.put(:status, "in_progress")
           |> Aggregate.put_if(:phase_id, Aggregate.get(payload, :phase_id))
       }}
    end
  end

  def handle_command(state, %{type: "run.update", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         :ok <- require_exists(state, run_id),
         :ok <- reject_terminal_mutation(state) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunUpdated",
         payload:
           payload
           |> Map.put(:run_id, run_id)
           |> drop_lifecycle_fields()
       }}
    end
  end

  def handle_command(state, %{type: "run.delete", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         :ok <- require_exists(state, run_id),
         :ok <- allow_delete_on_terminal(state) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunDeleted",
         payload: Map.put(payload, :run_id, run_id)
       }}
    end
  end

  def handle_command(state, %{type: "run.complete", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, project_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :project_id), :project_id),
         :ok <- require_exists(state, run_id) do
      if state.terminal? == true do
        {:ok,
         %{
           stream_id: "run:#{run_id}",
           event_type: "RunAlreadyCompleted",
           type: "RunAlreadyCompleted",
           source: "Run",
           payload: %{run_id: state.run_id || run_id}
         }}
      else
        {:ok,
         %{
           stream_id: "run:#{run_id}",
           event_type: "RunCompleted",
           payload: payload |> Map.put(:run_id, run_id) |> Map.put(:project_id, project_id)
         }}
      end
    end
  end

  def handle_command(state, %{type: "run.fail", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, project_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :project_id), :project_id),
         :ok <- require_exists(state, run_id),
         :ok <- reject_terminal_mutation(state) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunFailed",
         payload: payload |> Map.put(:run_id, run_id) |> Map.put(:project_id, project_id)
       }}
    end
  end

  def handle_command(state, %{type: "run.cancel", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         {:ok, project_id} <-
           Aggregate.required_binary(Aggregate.get(payload, :project_id), :project_id),
         :ok <- require_exists(state, run_id),
         :ok <- reject_terminal_mutation(state) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunCancelled",
         payload: payload |> Map.put(:run_id, run_id) |> Map.put(:project_id, project_id)
       }}
    end
  end

  def handle_command(state, %{type: "run.block", payload: payload}) do
    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         :ok <- require_exists(state, run_id),
         :ok <- reject_terminal_mutation(state) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: "RunBlocked",
         payload: Map.put(payload, :run_id, run_id)
       }}
    end
  end

  def handle_command(state, %{type: type, payload: payload})
      when type in [
             "run.pr.update",
             "run.pr.ready",
             "run.pr.retarget",
             "run.pr.reset",
             "run.pr.merge"
           ] do
    event_type =
      %{
        "run.pr.update" => "PrUpdated",
        "run.pr.ready" => "PrReady",
        "run.pr.retarget" => "PrRetargeted",
        "run.pr.reset" => "PrReset",
        "run.pr.merge" => "PrMerged"
      }[type]

    with {:ok, run_id} <- Aggregate.required_binary(Aggregate.get(payload, :run_id), :run_id),
         :ok <- require_exists(state, run_id),
         :ok <- allow_pr_lifecycle_on_terminal_runs(state, type),
         :ok <- require_pr_payload(type, payload) do
      {:ok,
       %{
         stream_id: "run:#{run_id}",
         event_type: event_type,
         payload: Map.put(payload, :run_id, run_id)
       }}
    end
  end

  def handle_command(_state, _command), do: :unhandled

  defp drop_lifecycle_fields(payload) do
    Map.drop(payload, [
      :status,
      "status",
      :terminal?,
      "terminal?",
      :completed_at,
      "completed_at",
      :failed_at,
      "failed_at",
      :cancelled_at,
      "cancelled_at",
      :blocked_at,
      "blocked_at"
    ])
  end

  defp require_pr_payload(type, payload) do
    required =
      [:project_id, :task_id, :pr_url, :branch_name]
      |> Kernel.++(
        case type do
          "run.pr.update" -> [:head_sha, :base_branch, :phase]
          "run.pr.ready" -> [:head_sha, :base_branch]
          "run.pr.retarget" -> [:old_base_branch, :new_base_branch, :head_sha]
          "run.pr.reset" -> [:action, :reason]
          "run.pr.merge" -> []
        end
      )

    with :ok <- require_required_binaries(payload, required),
         :ok <- validate_pr_reset_action(type, Aggregate.get(payload, :action)) do
      :ok
    end
  end

  defp require_required_binaries(_payload, []), do: :ok

  defp require_required_binaries(payload, [key | rest]) do
    with {:ok, _value} <- Aggregate.required_binary(Aggregate.get(payload, key), key) do
      require_required_binaries(payload, rest)
    end
  end

  defp validate_optional_binary(nil, _key), do: :ok

  defp validate_optional_binary(value, key) do
    case Aggregate.required_binary(value, key) do
      {:ok, _value} -> :ok
      error -> error
    end
  end

  defp validate_pr_reset_action("run.pr.reset", "closed"), do: :ok

  defp validate_pr_reset_action("run.pr.reset", action),
    do: {:error, {:invalid_pr_reset_action, action}}

  defp validate_pr_reset_action(_type, _action), do: :ok

  defp allow_pr_lifecycle_on_terminal_runs(_state, type)
       when type in [
              "run.pr.update",
              "run.pr.ready",
              "run.pr.retarget",
              "run.pr.reset",
              "run.pr.merge"
            ],
       do: :ok

  defp require_absent(%State{exists?: true}, run_id),
    do: {:error, {:already_exists, :run, run_id}}

  defp require_absent(%State{}, _run_id), do: :ok

  defp require_exists(%State{exists?: true}, _run_id), do: :ok
  defp require_exists(%State{}, run_id), do: {:error, {:not_found, :run, run_id}}

  defp reject_terminal_mutation(%State{terminal?: true, status: status}),
    do: {:error, {:run_terminal, status}}

  defp reject_terminal_mutation(%State{}), do: :ok

  # Allow delete for terminal runs that are not already deleted.
  # Delete is cleanup/tombstoning, not a normal lifecycle mutation.
  defp allow_delete_on_terminal(%State{status: "deleted"}),
    do: {:error, {:run_terminal, "deleted"}}

  defp allow_delete_on_terminal(%State{}), do: :ok

  defp next_attempt(nil), do: 1
  defp next_attempt(attempt) when is_integer(attempt), do: attempt + 1
  defp next_attempt(_attempt), do: 1
end
