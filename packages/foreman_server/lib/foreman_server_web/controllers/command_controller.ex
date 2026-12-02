defmodule ForemanServerWeb.CommandController do
  @moduledoc """
  Public command ingress for the Foreman JSON API.

  `POST /api/commands` is the **sole** external mutation surface. The
  body is forwarded to `ForemanServer.CommandGateway.dispatch_operator/2`
  which validates the envelope, gates on the operator allowlist
  (`CommandGateway.command_endpoint_types/0`, the single list of accepted
  command types, plus `CommandGateway.decision_operator_types/0`),
  enriches the payload, and dispatches to
  `CommandRouter`.

  The `aggregate_id` is derived from the payload (e.g. `task:<task_id>`
  for `task.create`); operators may supply it explicitly but the value
  must match the canonical `<prefix>:<id>` form.
  """

  use ForemanServerWeb, :controller

  require Logger

  alias ForemanServer.Aggregate.Actor
  alias ForemanServer.CommandGateway.Caller
  alias ForemanServer.CommandGateway
  alias ForemanServer.CommandTimeout

  @default_command_gateway_module CommandGateway
  # The allowlist lives in `CommandGateway` (one list, no copies here).
  @schedule_types CommandGateway.schedule_operator_types()
  @pr_operator_types CommandGateway.pr_operator_types()

  # The refusal of a `merge_approve` on a project with no `required_checks` (gate off) that the
  # operator did not acknowledge (AC-001-3). The body names the CLI flag that acknowledges it.
  @gate_off_not_acknowledged_message "this project has no required_checks, so its merge gate is off and no PR evidence was checked; " <>
                                       "to approve anyway, acknowledge it: foreman run approve-merge --acknowledge-gate-off " <>
                                       "(payload key acknowledge_gate_off: true)"

  def create(conn, params) do
    # The role `BearerAuth` resolved. An absent or unknown role is refused here: there is no
    # default caller, so a pipeline that skipped authentication cannot act as the operator.
    case Caller.from_role(conn.assigns[:api_role]) do
      {:ok, caller} -> create_as(conn, params, caller)
      :error -> role_forbidden(conn, nil, params["type"])
    end
  end

  defp create_as(conn, params, caller) do
    envelope = build_envelope(params)

    case envelope do
      {:ok, command} ->
        case dispatch_operator(command, caller) do
          {:ok, result} ->
            conn
            |> put_status(:created)
            |> json(%{status: "accepted", result: serialize_result(result)})

          {:error, {:command_not_allowed, type}} ->
            conn
            |> put_status(:forbidden)
            |> json(%{error: "command_not_allowed", type: type})

          # The gateway's seat scope (`CommandGateway.dispatch_operator/3`): nothing was dispatched.
          {:error, {:operator_only, type}} ->
            role_forbidden(conn, caller.role, type)

          {:error, {:invalid_envelope, reason}} ->
            conn
            |> put_status(:bad_request)
            |> json(%{error: "invalid_envelope", reason: inspect(reason)})

          {:error, {:wrong_expected_version, current_version}} ->
            conn
            |> put_status(:conflict)
            |> json(%{code: "version_conflict", current_version: current_version})

          {:error, :project_has_active_runs, run_ids} ->
            conn
            |> put_status(:conflict)
            |> json(%{code: "project_has_active_runs", run_ids: run_ids})

          # The aggregate did not answer in time. The command may still be applied; sending it
          # again with the same `command_id` is safe.
          {:error, %CommandTimeout{} = timeout} ->
            conn
            |> put_status(:gateway_timeout)
            |> json(%{
              code: "command_timeout",
              aggregate_id: timeout.aggregate_id,
              command_type: timeout.command_type,
              timeout_ms: timeout.timeout_ms,
              retryable: true
            })

          {:error, :gate_off_not_acknowledged = reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: inspect(reason), message: @gate_off_not_acknowledged_message})

          {:error, reason, detail} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: inspect(reason), detail: detail})

          {:error, reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: inspect(reason)})
        end

      {:error, reason} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_envelope", reason: inspect(reason)})
    end
  end

  defp role_forbidden(conn, role, type) do
    conn
    |> put_status(:forbidden)
    |> json(%{
      error: "role_forbidden",
      role: if(is_atom(role) and not is_nil(role), do: Atom.to_string(role), else: nil),
      type: if(is_binary(type), do: type, else: nil)
    })
  end

  defp dispatch_operator(command, caller) do
    result =
      case command_gateway_module() do
        @default_command_gateway_module -> CommandGateway.dispatch_operator(command, caller)
        module -> module.dispatch_operator(command, caller)
      end

    audit_seat_command(caller, command, result)
    result
  end

  # A seat credential is shared (no per-seat identity) and no event records who issued a
  # command, so every command a seat sends leaves one log line: type, ids and outcome, never
  # the payload (it can carry prompts). Values are `inspect`ed: they are client-supplied.
  defp audit_seat_command(%Caller{role: :seat}, command, result) do
    Logger.info(fn ->
      "api seat command " <>
        inspect(%{
          type: Map.get(command, :type),
          command_id: Map.get(command, :command_id),
          aggregate_id: Map.get(command, :aggregate_id),
          outcome: seat_outcome(result)
        })
    end)
  end

  defp audit_seat_command(%Caller{}, _command, _result), do: :ok

  defp seat_outcome({:ok, _result}), do: :accepted
  defp seat_outcome({:error, {:operator_only, _type}}), do: :refused
  defp seat_outcome({:error, %CommandTimeout{}}), do: :timeout
  defp seat_outcome(_error), do: :rejected

  defp command_gateway_module do
    Application.get_env(:foreman_server, :command_gateway_module, @default_command_gateway_module)
  end

  defp build_envelope(params) when is_map(params) do
    type = get_value(params, :type) || get_value(params, "type")
    payload = get_value(params, :payload) || get_value(params, "payload") || %{}

    cond do
      not (is_binary(type) and type != "") ->
        {:error, :invalid_envelope}

      not (accepted_type?(type) and is_map(payload)) ->
        {:error, :invalid_envelope}

      true ->
        case resolve_aggregate_id(type, payload, params) do
          {:ok, aggregate_id} ->
            {:ok,
             %{
               type: type,
               command_id:
                 get_value(params, :command_id) || get_value(params, "command_id") ||
                   default_command_id(),
               aggregate_id: aggregate_id,
               payload: payload
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  defp build_envelope(_), do: {:error, :invalid_envelope}

  defp accepted_type?(type),
    do:
      type in CommandGateway.command_endpoint_types() or
        type in CommandGateway.decision_operator_types()

  # No-id task.create: returns nil so the gateway resolves the backend ID.
  defp resolve_aggregate_id("task.create", payload, params) do
    task_id = get_value(payload, :task_id) || get_value(payload, "task_id")
    supplied = get_value(params, :aggregate_id) || get_value(params, "aggregate_id")

    cond do
      is_binary(task_id) and task_id != "" ->
        expected_id = "task:#{task_id}"

        cond do
          is_nil(supplied) or supplied == "" -> {:ok, expected_id}
          supplied == expected_id -> {:ok, supplied}
          true -> {:error, :aggregate_id_mismatch}
        end

      is_nil(task_id) and (is_nil(supplied) or supplied == "") ->
        {:ok, nil}

      true ->
        {:error, :aggregate_id_mismatch}
    end
  end

  # Schedules live on the composite stream `schedule:<project_id>:<schedule_id>`,
  # so the `<prefix>:<id>` derivation below cannot build it. `schedule.create`
  # with no `schedule_id` returns a nil aggregate id and the gateway generates
  # one, like the no-id `task.create` above.
  defp resolve_aggregate_id(type, payload, params) when type in @schedule_types do
    project_id = get_value(payload, :project_id) || get_value(payload, "project_id")
    schedule_id = get_value(payload, :schedule_id) || get_value(payload, "schedule_id")
    supplied = get_value(params, :aggregate_id) || get_value(params, "aggregate_id")

    cond do
      not is_binary(project_id) or project_id == "" ->
        {:error, :missing_id_field}

      type == "schedule.create" and is_nil(schedule_id) and (is_nil(supplied) or supplied == "") ->
        {:ok, nil}

      not is_binary(schedule_id) or schedule_id == "" ->
        {:error, :missing_id_field}

      true ->
        expected_id = ForemanServer.Aggregates.Schedule.stream_id(project_id, schedule_id)

        cond do
          is_nil(supplied) or supplied == "" -> {:ok, expected_id}
          supplied == expected_id -> {:ok, supplied}
          true -> {:error, :aggregate_id_mismatch}
        end
    end
  end

  # Tool-call decisions live on the composite stream `tool_call:<run_id>:<tool_call_id>`
  # (`:` escaped), so the `<prefix>:<id>` derivation below cannot build it. The
  # stream is derived from the payload only; a supplied aggregate_id must equal it.
  defp resolve_aggregate_id(type, payload, params) when type in ["tool.approve", "tool.deny"] do
    run_id = get_value(payload, :run_id)
    tool_call_id = get_value(payload, :tool_call_id)
    supplied = get_value(params, :aggregate_id) || get_value(params, "aggregate_id")

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, :missing_id_field}

      not is_binary(tool_call_id) or tool_call_id == "" ->
        {:error, :missing_id_field}

      true ->
        expected_id = ForemanServer.Aggregates.ToolCall.stream_id(run_id, tool_call_id)

        cond do
          is_nil(supplied) or supplied == "" -> {:ok, expected_id}
          supplied == expected_id -> {:ok, supplied}
          true -> {:error, :aggregate_id_mismatch}
        end
    end
  end

  # Answers live on the composite stream `question:<run_id>:<question_id>`.
  defp resolve_aggregate_id("question.answer", payload, params) do
    run_id = get_value(payload, :run_id)
    question_id = get_value(payload, :question_id)
    supplied = get_value(params, :aggregate_id) || get_value(params, "aggregate_id")

    cond do
      not is_binary(run_id) or run_id == "" ->
        {:error, :missing_id_field}

      not is_binary(question_id) or question_id == "" ->
        {:error, :missing_id_field}

      true ->
        expected_id = ForemanServer.Aggregates.OperatorQuestion.stream_id(run_id, question_id)

        cond do
          is_nil(supplied) or supplied == "" -> {:ok, expected_id}
          supplied == expected_id -> {:ok, supplied}
          true -> {:error, :aggregate_id_mismatch}
        end
    end
  end

  defp resolve_aggregate_id(type, payload, params) do
    expected_prefix = aggregate_prefix(type)
    id_field = id_field_for(type)
    id = get_value(payload, id_field)

    cond do
      not is_binary(id) or id == "" ->
        {:error, :missing_id_field}

      expected_prefix == "" ->
        {:error, :unknown_aggregate}

      true ->
        supplied = get_value(params, :aggregate_id) || get_value(params, "aggregate_id")
        expected_id = "#{expected_prefix}:#{id}"

        cond do
          is_nil(supplied) or supplied == "" -> {:ok, expected_id}
          supplied == expected_id -> {:ok, supplied}
          is_binary(supplied) -> {:error, :aggregate_id_mismatch}
          true -> {:ok, expected_id}
        end
    end
  end

  defp aggregate_prefix("project.register"), do: "project"
  defp aggregate_prefix("project.update"), do: "project"
  defp aggregate_prefix("project.reactivate"), do: "project"
  defp aggregate_prefix("project.environment.set"), do: "project"
  defp aggregate_prefix("project.archive"), do: "project"
  defp aggregate_prefix("project.pause"), do: "project"
  defp aggregate_prefix("project.resume"), do: "project"
  defp aggregate_prefix("project.adopt"), do: "project"
  defp aggregate_prefix("project.repo.add"), do: "project"
  defp aggregate_prefix("project.repo.remove"), do: "project"
  defp aggregate_prefix("task.create"), do: "task"
  defp aggregate_prefix("task.approve"), do: "task"
  defp aggregate_prefix("coordinator.message"), do: "coordinator"
  defp aggregate_prefix("coordinator.restart"), do: "coordinator"
  defp aggregate_prefix("task.retry"), do: "task"
  defp aggregate_prefix("task.update"), do: "task"
  defp aggregate_prefix("run.cancel"), do: "run"
  defp aggregate_prefix("run.pause"), do: "run"
  defp aggregate_prefix("run.resume"), do: "run"
  defp aggregate_prefix("run.remove"), do: "run"
  defp aggregate_prefix("run.reset"), do: "run"
  defp aggregate_prefix("run.steer"), do: "run"
  defp aggregate_prefix("merge_approve"), do: "run"
  defp aggregate_prefix("run.pr.merge"), do: "run"
  defp aggregate_prefix("thread.resolve"), do: "thread"
  defp aggregate_prefix("thread.reopen"), do: "thread"
  defp aggregate_prefix(type) when type in @pr_operator_types, do: "run"
  defp aggregate_prefix(_), do: ""

  defp id_field_for("project.register"), do: :project_id
  defp id_field_for("project.update"), do: :project_id
  defp id_field_for("project.reactivate"), do: :project_id
  defp id_field_for("project.environment.set"), do: :project_id
  defp id_field_for("project.archive"), do: :project_id
  defp id_field_for("project.pause"), do: :project_id
  defp id_field_for("project.resume"), do: :project_id
  defp id_field_for("project.adopt"), do: :project_id
  defp id_field_for("project.repo.add"), do: :project_id
  defp id_field_for("project.repo.remove"), do: :project_id
  defp id_field_for("task.create"), do: :task_id
  defp id_field_for("task.approve"), do: :task_id
  defp id_field_for("task.retry"), do: :task_id
  defp id_field_for("coordinator.message"), do: :project_id
  defp id_field_for("coordinator.restart"), do: :project_id
  defp id_field_for("task.update"), do: :task_id
  defp id_field_for("run.cancel"), do: :run_id
  defp id_field_for("run.pause"), do: :run_id
  defp id_field_for("run.resume"), do: :run_id
  defp id_field_for("run.remove"), do: :run_id
  defp id_field_for("run.reset"), do: :run_id
  defp id_field_for("run.steer"), do: :run_id
  defp id_field_for("merge_approve"), do: :run_id
  defp id_field_for("run.pr.merge"), do: :run_id
  defp id_field_for("thread.resolve"), do: :thread_id
  defp id_field_for("thread.reopen"), do: :thread_id
  defp id_field_for(type) when type in @pr_operator_types, do: :run_id
  defp id_field_for(_), do: nil

  defp default_command_id do
    "op:#{System.unique_integer([:positive])}:#{System.os_time(:nanosecond)}"
  end

  defp get_value(map, key) do
    cond do
      is_atom(key) ->
        Map.get(map, key) || Map.get(map, Atom.to_string(key))

      is_binary(key) ->
        Map.get(map, key) || safe_atom_fetch(map, key)
    end
  end

  defp safe_atom_fetch(map, key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  # `replayed` is part of every accepted result: true when the command id was already
  # recorded and the recorded event is being returned instead of a fresh effect.
  defp serialize_result(result),
    do: Map.put(serialize(result), :replayed, Actor.replayed?(result))

  defp serialize(result) when is_map(result) do
    payload = get_value(result, :payload)

    cond do
      # task.create results carry BOTH task_id and project_id in their
      # payload (TaskCreated event). Match the task branch first so the
      # `external_id` surface is reachable; the project branch handles
      # ProjectRegistered / ProjectUpdated / ProjectArchived envelopes.
      is_map(payload) and is_binary(get_value(payload, :task_id)) ->
        task_id = get_value(payload, :task_id)
        external_id = get_value(payload, :external_id)
        approval_id = get_value(payload, :approval_id)
        run_id = get_value(payload, :run_id)
        # Surface the Bead ID (payload.external_id) when present so
        # `foreman task create` can print the linked bead on stdout.
        # The Actor hook populates this for any task.create project that
        # has a configured :create provider (e.g. BeadsAdapter) — the
        # Bead ID is set even when the operator issued the command.
        # Operator-issued tasks on projects WITHOUT a :create provider
        # omit the field entirely. `approval_id`/`run_id` are present on
        # a `task.approve` result (including the auto_approve chain
        # dispatched from `task.create`), so a one-call ad-hoc dispatch
        # gets them on the same response, matching the retired
        # `work.submit`'s ergonomics.
        %{task_id: task_id}
        |> maybe_put_serialized(:external_id, external_id)
        |> maybe_put_serialized(:approval_id, approval_id)
        |> maybe_put_serialized(:run_id, run_id)

      # Schedule events carry both ids; the caller needs `schedule_id` (it is
      # generated server-side when `schedule.create` supplies none).
      is_map(payload) and is_binary(get_value(payload, :schedule_id)) ->
        %{
          project_id: get_value(payload, :project_id),
          schedule_id: get_value(payload, :schedule_id)
        }

      is_map(payload) and is_binary(get_value(payload, :project_id)) ->
        %{project_id: get_value(payload, :project_id)}

      true ->
        %{raw: inspect(result)}
    end
  end

  defp serialize({:ok, _events}), do: %{events: 1}
  defp serialize(other), do: %{raw: inspect(other)}

  defp maybe_put_serialized(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp maybe_put_serialized(map, _key, _value), do: map
end
