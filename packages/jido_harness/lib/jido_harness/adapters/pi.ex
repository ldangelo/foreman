defmodule Jido.Harness.Adapters.Pi do
  @moduledoc "Official Pi coding-agent adapter using JSON event-stream mode."
  @behaviour Jido.Harness.Adapter

  alias Jido.Harness.{
    AdapterSpec,
    Adapters.CLIStream,
    Adapters.Helpers,
    Capabilities,
    Error,
    Event,
    ProcessManager,
    RunRequest,
    SessionRequest
  }

  @auth_envs [
    "AI_GATEWAY_API_KEY",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_OAUTH_TOKEN",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_PROFILE",
    "AZURE_OPENAI_API_KEY",
    "CEREBRAS_API_KEY",
    "CLOUDFLARE_API_KEY",
    "DEEPSEEK_API_KEY",
    "FIREWORKS_API_KEY",
    "GEMINI_API_KEY",
    "GROQ_API_KEY",
    "HF_TOKEN",
    "KIMI_API_KEY",
    "MINIMAX_API_KEY",
    "MISTRAL_API_KEY",
    "MOONSHOT_API_KEY",
    "NVIDIA_API_KEY",
    "OPENAI_API_KEY",
    "OPENCODE_API_KEY",
    "OPENROUTER_API_KEY",
    "TOGETHER_API_KEY",
    "XAI_API_KEY",
    "XIAOMI_API_KEY",
    "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
    "XIAOMI_TOKEN_PLAN_CN_API_KEY",
    "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
    "ZAI_API_KEY",
    "ZAI_CODING_CN_API_KEY"
  ]

  @provider_options [
    :cli_path,
    :model_provider,
    :continue,
    :fork_session,
    :no_session,
    :session_dir,
    :session_name,
    :project_trust,
    :extensions,
    :skills,
    :no_extensions,
    :no_skills,
    :no_context_files,
    :offline,
    :extra_args,
    :live_input
  ]

  @read_only_tools ["read", "grep", "find", "ls"]

  @reserved_args [
    "--mode",
    "--print",
    "-p",
    "--provider",
    "--model",
    "--api-key",
    "--thinking",
    "--session",
    "--session-id",
    "--continue",
    "-c",
    "--resume",
    "-r",
    "--fork",
    "--no-session",
    "--session-dir",
    "--name",
    "-n",
    "--tools",
    "-t",
    "--no-tools",
    "-nt",
    "--no-builtin-tools",
    "-nbt",
    "--exclude-tools",
    "-xt",
    "--system-prompt",
    "--append-system-prompt",
    "--approve",
    "-a",
    "--no-approve",
    "-na",
    "--extension",
    "-e",
    "--skill",
    "--no-extensions",
    "--no-skills",
    "--no-context-files",
    "-nc",
    "--offline",
    "--export",
    "--list-models",
    "--help",
    "-h",
    "--version",
    "-v"
  ]

  @impl true
  def spec do
    %AdapterSpec{
      provider: :pi,
      name: "Pi",
      executable: "pi",
      docs_url: "https://github.com/earendil-works/pi/tree/main/packages/coding-agent",
      capabilities: %Capabilities{
        streaming?: true,
        tool_calls?: true,
        tool_results?: true,
        thinking?: true,
        resume?: true,
        usage?: true,
        native_cancel?: true
      },
      default_session_transport: :rpc,
      session_transports: [
        %Jido.Harness.SessionTransportSpec{
          name: :rpc,
          adapter: Jido.Harness.SessionAdapters.PiRPC,
          capabilities: %Jido.Harness.InteractionCapabilities{
            transport: :rpc,
            process: :persistent,
            multi_turn: :native,
            follow_up: :managed,
            steer: :native,
            interrupt: :native,
            dynamic_model: :native,
            dynamic_configuration: :native
          },
          session_options: [
            :model,
            :provider_session_id,
            :system_prompt,
            :allowed_tools,
            :disallowed_tools,
            :approval_mode,
            :sandbox_mode,
            :reasoning_effort,
            :env
          ],
          session_provider_options: :adapter,
          turn_options: [:reasoning_effort],
          configuration_options: [:model, :reasoning_effort]
        }
      ],
      normalized_options: [
        :model,
        :provider_session_id,
        :system_prompt,
        :allowed_tools,
        :disallowed_tools,
        :approval_mode,
        :sandbox_mode,
        :attachments,
        :reasoning_effort
      ],
      normalized_values: %{
        approval_mode: [:default, :auto_approve],
        sandbox_mode: [:default, :read_only, :unrestricted]
      },
      provider_options: @provider_options,
      install: %{npm: "@earendil-works/pi-coding-agent", npm_args: ["--ignore-scripts"]}
    }
  end

  @impl true
  def run(%RunRequest{} = request, context) do
    options = Helpers.provider_options(request.provider_options, @provider_options)

    with {:ok, argv} <- build_argv(request, options) do
      executable = options[:cli_path] || Helpers.cli_path(context.config, spec().executable)

      if options[:live_input] == true do
        mapper = track(cancel_ui_requests(&map_live_event/1, context))

        CLIStream.run(:pi, prepare_request(request), context, executable, argv, mapper, :nothing,
          live_input: [
            Jason.encode!(%{"id" => "foreman-prompt", "type" => "prompt", "message" => request.prompt}) <> "\n",
            Jason.encode!(%{"id" => "foreman-get-state", "type" => "get_state"}) <> "\n"
          ],
          stream_end: &stream_end/1
        )
      else
        CLIStream.run(:pi, prepare_request(request), context, executable, argv, track(&map_event/1), :nothing,
          stream_end: &stream_end/1
        )
      end
    end
  end

  @impl true
  def status(config),
    do:
      Helpers.status(:pi, spec().executable, @auth_envs, config,
        capabilities: spec().capabilities,
        compatibility_argv: ["--help"],
        compatibility_pattern: "--mode"
      )

  @impl true
  def install(_config, options),
    do: Helpers.install_npm(:pi, "@earendil-works/pi-coding-agent", options, ["--ignore-scripts"])

  @impl true
  def cancel(run_id, _context), do: Helpers.cancel_cli_run(run_id)

  @impl true
  # `pi --mode rpc` `steer`: queued by pi and injected after the in-flight tool call
  # finishes (docs/spikes/LS1/pi-steer2.txt).
  def live_input_line(input_id, text) when is_binary(input_id) and is_binary(text),
    do: Jason.encode!(%{"id" => input_id, "type" => "steer", "message" => text}) <> "\n"

  @doc false
  def prepare_request(%RunRequest{} = request) do
    env = request.env |> Map.put("PI_SKIP_VERSION_CHECK", "1") |> Map.put("PI_TELEMETRY", "0")
    %{request | env: env}
  end

  @doc false
  def build_argv(%RunRequest{} = request, options) do
    with :ok <- validate_options(request, options),
         {:ok, trust_args} <- project_trust(options[:project_trust]),
         {:ok, tool_args} <- tool_args(request),
         {:ok, extensions} <- string_list(options[:extensions], :extensions),
         {:ok, skills} <- string_list(options[:skills], :skills),
         {:ok, extra_args} <- extra_args(options[:extra_args]) do
      argv =
        [
          "--mode",
          if(options[:live_input] == true, do: "rpc", else: "json")
        ] ++
          pair("--provider", options[:model_provider]) ++
          pair("--model", request.model) ++
          pair("--thinking", request.reasoning_effort) ++
          pair("--session", request.provider_session_id) ++
          flag("--continue", options[:continue]) ++
          pair("--fork", options[:fork_session]) ++
          flag("--no-session", options[:no_session]) ++
          pair("--session-dir", options[:session_dir]) ++
          pair("--name", options[:session_name]) ++
          tool_args ++
          list_pair("--exclude-tools", request.disallowed_tools) ++
          pair("--system-prompt", request.system_prompt) ++
          trust_args ++
          repeat("--extension", extensions) ++
          repeat("--skill", skills) ++
          flag("--no-extensions", options[:no_extensions]) ++
          flag("--no-skills", options[:no_skills]) ++
          flag("--no-context-files", options[:no_context_files]) ++
          flag("--offline", options[:offline]) ++
          extra_args ++ prompt_args(options[:live_input], request)

      {:ok, argv}
    end
  end

  @doc false
  def build_session_argv(%SessionRequest{} = request, options) do
    run_request =
      RunRequest.new!(%{
        prompt: "interactive-session",
        cwd: request.cwd,
        model: request.model,
        provider_session_id: request.provider_session_id,
        system_prompt: request.system_prompt,
        allowed_tools: request.allowed_tools,
        disallowed_tools: request.disallowed_tools,
        approval_mode: request.approval_mode,
        sandbox_mode: request.sandbox_mode,
        reasoning_effort: request.reasoning_effort,
        env: request.env,
        provider_options: request.provider_options
      })

    with :ok <- validate_options(run_request, options),
         {:ok, trust_args} <- project_trust(options[:project_trust]),
         {:ok, tool_args} <- tool_args(run_request),
         {:ok, extensions} <- string_list(options[:extensions], :extensions),
         {:ok, skills} <- string_list(options[:skills], :skills),
         {:ok, extra_args} <- extra_args(options[:extra_args]) do
      {:ok,
       ["--mode", "rpc"] ++
         pair("--provider", options[:model_provider]) ++
         pair("--model", request.model) ++
         pair("--thinking", request.reasoning_effort) ++
         pair("--session", request.provider_session_id) ++
         flag("--continue", options[:continue]) ++
         pair("--fork", options[:fork_session]) ++
         flag("--no-session", options[:no_session]) ++
         pair("--session-dir", options[:session_dir]) ++
         pair("--name", options[:session_name]) ++
         tool_args ++
         list_pair("--exclude-tools", request.disallowed_tools) ++
         pair("--system-prompt", request.system_prompt) ++
         trust_args ++
         repeat("--extension", extensions) ++
         repeat("--skill", skills) ++
         flag("--no-extensions", options[:no_extensions]) ++
         flag("--no-skills", options[:no_skills]) ++
         flag("--no-context-files", options[:no_context_files]) ++
         flag("--offline", options[:offline]) ++ extra_args}
    end
  end

  # rpc mode carries the prompt as a stdin command, never argv, and has no file
  # attachment channel: refuse rather than drop them.
  defp prompt_args(true, _request), do: []
  defp prompt_args(_other, request), do: Enum.map(request.attachments, &("@" <> &1)) ++ [request.prompt]

  @doc false
  # Streaming-input (`--mode rpc`) records. rpc emits no `session` header, so the
  # session id comes from the `get_state` response; a user `message_start` is the
  # consumption of a stdin message; `agent_settled` means the agent is idle.
  def map_live_event(%{"type" => "message_start", "message" => %{"role" => "user", "content" => content}} = raw) do
    [
      Helpers.event(
        :pi,
        :input_accepted,
        nil,
        %{"kind" => "message", "input_id" => nil, "text" => content_text(content)},
        raw
      )
    ]
  end

  def map_live_event(%{"type" => "agent_settled"} = raw), do: [Helpers.event(:pi, :input_idle, nil, %{}, raw)]

  def map_live_event(
        %{"type" => "response", "command" => "get_state", "success" => true, "data" => %{"sessionId" => session_id}} =
          raw
      )
      when is_binary(session_id),
      do: [Helpers.event(:pi, :provider_event, session_id, %{"kind" => "session_state"}, raw)]

  # A `prompt` pi cannot start (no API key for the model, compaction in progress, ...) is answered
  # with a failed `response`, after which pi stays alive and silent: no agent_start, no agent_end, no
  # agent_settled. For the run's own prompt that failure IS the outcome, and in rpc mode nothing
  # else would ever end the run.
  def map_live_event(%{"type" => "response", "command" => "prompt", "success" => false} = raw) do
    error = Map.get(raw, "error")
    message = if is_binary(error) and error != "", do: error, else: "Pi rejected the prompt"
    [Helpers.event(:pi, :run_failed, nil, %{"error" => message}, raw)]
  end

  def map_live_event(raw), do: map_event(raw)

  @doc false
  def map_event(%{"type" => "session", "id" => session_id} = raw) do
    [Helpers.event(:pi, :run_started, session_id, raw, raw)]
  end

  def map_event(%{"type" => "turn_start"} = raw),
    do: [Helpers.event(:pi, :turn_started, nil, %{}, raw)]

  def map_event(%{"type" => "turn_end"} = raw),
    do: [Helpers.event(:pi, :turn_completed, nil, %{}, raw)]

  def map_event(
        %{
          "type" => "message_update",
          "assistantMessageEvent" => %{"type" => "text_delta", "delta" => text}
        } = raw
      )
      when is_binary(text),
      do: [Helpers.event(:pi, :output_text_delta, nil, %{"text" => text}, raw)]

  def map_event(
        %{
          "type" => "message_update",
          "assistantMessageEvent" => %{"type" => "thinking_delta", "delta" => text}
        } = raw
      )
      when is_binary(text),
      do: [Helpers.event(:pi, :thinking_delta, nil, %{"text" => text}, raw)]

  def map_event(%{"type" => "message_end", "message" => %{"role" => "assistant"} = message} = raw) do
    text = content_text(Map.get(message, "content"))
    usage = Map.get(message, "usage")

    []
    |> maybe_event(text != "", fn ->
      Helpers.event(:pi, :output_text_final, nil, %{"text" => text}, raw)
    end)
    |> maybe_event(is_map(usage), fn -> Helpers.event(:pi, :usage, nil, usage, raw) end)
    |> case do
      [] -> [provider_event(raw)]
      events -> events
    end
  end

  def map_event(%{"type" => "tool_execution_start"} = raw) do
    [
      Helpers.event(
        :pi,
        :tool_call,
        nil,
        %{
          "call_id" => Map.get(raw, "toolCallId"),
          "name" => Map.get(raw, "toolName"),
          "input" => Map.get(raw, "args", %{})
        },
        raw
      )
    ]
  end

  def map_event(%{"type" => "tool_execution_end"} = raw) do
    [
      Helpers.event(
        :pi,
        :tool_result,
        nil,
        %{
          "call_id" => Map.get(raw, "toolCallId"),
          "name" => Map.get(raw, "toolName"),
          "output" => Map.get(raw, "result"),
          "is_error" => Map.get(raw, "isError", false)
        },
        raw
      )
    ]
  end

  def map_event(%{"type" => "agent_end", "willRetry" => false, "messages" => messages} = raw)
      when is_list(messages) do
    case last_assistant(messages) do
      %{"stopReason" => "error"} = message ->
        error = Map.get(message, "errorMessage", "Pi request failed")
        [Helpers.event(:pi, :run_failed, nil, %{"error" => error}, raw)]

      %{"stopReason" => "aborted"} = message ->
        reason = Map.get(message, "errorMessage", "Pi request aborted")
        [Helpers.event(:pi, :run_cancelled, nil, %{"reason" => reason}, raw)]

      _message ->
        [provider_event(raw)]
    end
  end

  # pi's retry loop gave up (`success: false`) after an earlier turn may have succeeded; no later `agent_end`
  # need carry the failure. `"Retry cancelled"` is pi 1.7.0's text for an aborted retry (see UPSTREAM_PIN.md).
  def map_event(%{"type" => "auto_retry_end", "success" => false, "finalError" => "Retry cancelled"} = raw),
    do: [Helpers.event(:pi, :run_cancelled, nil, %{"reason" => "Retry cancelled"}, raw)]

  def map_event(%{"type" => "auto_retry_end", "success" => false} = raw) do
    error =
      case raw do
        %{"finalError" => error} when is_binary(error) and error != "" -> error
        _raw -> "Pi retries exhausted"
      end

    [Helpers.event(:pi, :run_failed, nil, %{"error" => error}, raw)]
  end

  def map_event(raw) when is_map(raw), do: [provider_event(raw)]

  def map_event(raw),
    do: [Helpers.event(:pi, :provider_event, nil, %{"mapped" => false, "value_type" => value_type(raw)}, raw)]

  defp validate_options(%{attachments: [_ | _]}, %{live_input: true}),
    do: conflict("attachments and provider live_input")

  defp validate_options(%{provider_session_id: session_id}, %{continue: true}) when is_binary(session_id),
    do: conflict("provider_session_id and provider continue")

  defp validate_options(%{provider_session_id: session_id}, %{fork_session: fork})
       when is_binary(session_id) and is_binary(fork),
       do: conflict("provider_session_id and provider fork_session")

  defp validate_options(_request, %{continue: true, fork_session: fork}) when is_binary(fork),
    do: conflict("provider continue and fork_session")

  defp validate_options(%{provider_session_id: session_id}, %{no_session: true}) when is_binary(session_id),
    do: conflict("provider_session_id and provider no_session")

  defp validate_options(_request, %{continue: true, no_session: true}),
    do: conflict("provider continue and no_session")

  defp validate_options(_request, %{fork_session: fork, no_session: true}) when is_binary(fork),
    do: conflict("provider fork_session and no_session")

  defp validate_options(_request, _options), do: :ok

  defp conflict(fields), do: {:error, Error.validation("Pi #{fields} cannot be combined", provider: :pi)}

  defp content_text(text) when is_binary(text), do: text

  defp content_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _block -> []
    end)
    |> IO.iodata_to_binary()
  end

  defp content_text(_content), do: ""

  defp last_assistant(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&match?(%{"role" => "assistant"}, &1))
  end

  defp maybe_event(events, true, function), do: events ++ [function.()]
  defp maybe_event(events, false, _function), do: events

  defp provider_event(raw),
    do: Helpers.event(:pi, :provider_event, nil, %{"type" => Map.get(raw, "type"), "mapped" => false}, raw)

  # In rpc mode pi shows an extension's `ctx.ui` dialogs (`select`, `confirm`, `input`, `editor`) as an
  # `extension_ui_request` that blocks the extension until the client sends an `extension_ui_response` with the same
  # id. `notify`, `setStatus`, `setWidget`, `setTitle` and `set_editor_text` are fire-and-forget: they take no answer
  # (pi 1.5.0, `docs/rpc-extension-ui.md`). `ctx.hasUI` is true in rpc mode, so the `ask` tool of an extension raises a
  # dialog in a phase, where nobody can answer it: run-ec9d1ce7 and run-552e1f41 sat on one for 5 and 45+ minutes (a
  # phase has no deadline unless it sets `timeout_minutes`). A dialog is therefore answered `cancelled` on pi's stdin
  # the moment it is read, the answer a dismissed dialog gets: the extension receives `undefined` (`false` for
  # `confirm`), the `ask` call returns and the turn goes on.
  @ui_dialogs ["select", "confirm", "input", "editor"]

  defp cancel_ui_requests(mapper, context) do
    fn
      %{"type" => "extension_ui_request", "method" => method, "id" => id} = raw when method in @ui_dialogs ->
        [cancel_ui_request(raw, id, context)]

      raw ->
        mapper.(raw)
    end
  end

  # The answer is recorded as a `provider_event`: its payload says what was asked, while the request itself stays in the
  # event's in-memory `raw` (never journaled). An answer that cannot be written (no live pi process to write to, or the
  # process manager refuses the write) is recorded as `ui_request_unanswered` and the run goes on: pi is ending. A write
  # into a stdin the run has already closed is accepted and dropped by the process manager (erlexec ignores data sent to
  # a closed stdin), so that answer reads `ui_request_cancelled` too: pi shuts down when its stdin ends.
  defp cancel_ui_request(%{"method" => method} = raw, id, context) do
    manager = Map.get(context, :process_manager, ProcessManager)
    answer = Jason.encode!(%{"type" => "extension_ui_response", "id" => id, "cancelled" => true}) <> "\n"

    outcome =
      with {:ok, process_id} <- Helpers.live_process_id(manager, context.run_id),
           :ok <- manager.send_input(process_id, answer) do
        %{"kind" => "ui_request_cancelled"}
      else
        {:error, reason} -> %{"kind" => "ui_request_unanswered", "error" => inspect(reason)}
      end

    payload = Map.merge(outcome, %{"method" => method, "request_id" => id, "title" => raw["title"]})
    Helpers.event(:pi, :provider_event, nil, payload, raw)
  end

  # What `stream_end/1` is asked about. `run/2` keeps it as the mapper state (`track/1`): `:nothing`
  # until pi reports an assistant turn, then `:turn_ok` or `{:turn_failed, error}` for the latest one,
  # and `:reported` once a mapped event (`run_failed`, `run_cancelled`) has ended the run.
  @typedoc false
  @type stream_outcome :: :nothing | :turn_ok | {:turn_failed, String.t()} | :reported

  # The outcome of a pi run can be missing from the mapped events, and the run then reads as a success. In
  # run-4290a162 a global extension put a BEL in front of every `agent_end` (the final `willRetry: false` one never
  # decoded either), so once the HTTP 429 retries ran out only `agent_settled`, an idle that reads as success, was
  # left: seven phases the model never answered were recorded as completed. A pi that ended its process without
  # writing `agent_end` at all would read the same way. `stream_end/1` fails such a run from what `track/1` kept,
  # whatever became of the terminal record.
  #
  # `stream_end/1` only runs when pi EXITS 0. In live-input mode the harness closes pi's stdin on `agent_settled`
  # and, if pi does not exit within the exit grace, stops it and finishes the run from what it recorded: with no
  # terminal event that is a completion (foreman-n0td6: an errored final turn, whose failed attempt pi had left out
  # of `agent_end`'s messages, was recorded as a completed phase 10 s later). So `agent_settled` itself must fail a
  # run whose latest turn failed: pi emits it once, after its retry loop is over (a pending retry keeps the loop
  # running), so a failed latest turn at that point is the final outcome. A settle with `aborted: true` (the run was
  # aborted, so the failed turn may be the abort's own doing) is left to the mapper, which reads it as an idle;
  # `stream_end/1` still fails it if pi then exits 0 with the failed turn as its latest. The conversion wraps both the
  # live mapper and `map_event/1` (json mode), where `agent_settled` is otherwise only a provider event.
  defp track(mapper) do
    fn raw, outcome ->
      case failed_settle(raw, outcome) do
        {:ok, error} ->
          {[Helpers.event(:pi, :run_failed, nil, %{"error" => error}, raw)], :reported}

        :none ->
          events = mapper.(raw)
          {events, next_outcome(outcome, events, raw)}
      end
    end
  end

  defp failed_settle(%{"type" => "agent_settled", "aborted" => true}, _outcome), do: :none
  defp failed_settle(%{"type" => "agent_settled"}, {:turn_failed, error}), do: {:ok, error}
  defp failed_settle(_raw, _outcome), do: :none

  # A mapped terminal event already told the harness how the run ended; nothing may contradict it.
  defp next_outcome(:reported, _events, _raw), do: :reported

  defp next_outcome(outcome, events, raw) do
    if Enum.any?(events, &Event.run_terminal?/1), do: :reported, else: turn_outcome(outcome, raw)
  end

  # pi reports an assistant turn as `message_end` and again as `turn_end`. The latest turn decides, so a
  # turn that failed and was then retried successfully does not fail the run.
  defp turn_outcome(_outcome, %{"type" => type, "message" => %{"role" => "assistant"} = message})
       when type in ["message_end", "turn_end"] do
    if message["stopReason"] == "error", do: {:turn_failed, error_text(message)}, else: :turn_ok
  end

  defp turn_outcome(outcome, _raw), do: outcome

  # The default `map_event/1` gives an `agent_end` that carries no `errorMessage`.
  defp error_text(%{"errorMessage" => error}) when is_binary(error) and error != "", do: error
  defp error_text(_message), do: "Pi request failed"

  # `CLIStream`'s `stream_end` hook, asked once pi has exited 0 (see `run/2`). A non-zero exit, a
  # timeout and a cancel already end the run on their own.
  @doc false
  @spec stream_end(stream_outcome()) :: :ok | {:run_failed, String.t()}
  def stream_end(:reported), do: :ok
  def stream_end(:turn_ok), do: :ok
  def stream_end({:turn_failed, error}), do: {:run_failed, error}

  def stream_end(:nothing),
    do: {:run_failed, "Pi exited without reporting a turn or a terminal event (no agent_end or agent_settled)."}

  defp project_trust(nil), do: {:ok, []}
  defp project_trust(:default), do: {:ok, []}
  defp project_trust(:approve), do: {:ok, ["--approve"]}
  defp project_trust(:deny), do: {:ok, ["--no-approve"]}

  defp project_trust(_value),
    do: {:error, Error.validation("Pi project_trust must be :default, :approve, or :deny", provider: :pi)}

  defp tool_args(%{sandbox_mode: :read_only, allowed_tools: nil}),
    do: {:ok, list_pair("--tools", @read_only_tools)}

  defp tool_args(%{sandbox_mode: :read_only, allowed_tools: tools}) do
    if Enum.all?(tools, &(&1 in @read_only_tools)) do
      {:ok, list_pair("--tools", tools)}
    else
      {:error,
       Error.validation("Pi read-only sandbox accepts only read, grep, find, and ls tools",
         provider: :pi,
         details: %{field: :allowed_tools}
       )}
    end
  end

  defp tool_args(%{sandbox_mode: mode, allowed_tools: tools}) when mode in [:default, :unrestricted],
    do: {:ok, list_pair("--tools", tools)}

  defp tool_args(%{sandbox_mode: mode}),
    do: {:error, Error.validation("Pi cannot represent sandbox mode", provider: :pi, details: %{value: mode})}

  defp flag(flag, true), do: [flag]
  defp flag(_flag, _value), do: []
  defp pair(_flag, nil), do: []
  defp pair(flag, value), do: [flag, to_string(value)]
  defp list_pair(_flag, nil), do: []
  defp list_pair(flag, values), do: [flag, Enum.join(values, ",")]
  defp repeat(flag, values), do: Enum.flat_map(values, &pair(flag, &1))

  defp string_list(nil, _field), do: {:ok, []}

  defp string_list(values, field) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: {:ok, values}, else: string_list(:invalid, field)
  end

  defp string_list(_values, field),
    do: {:error, Error.validation("Pi #{field} must be a list of strings", provider: :pi)}

  defp extra_args(nil), do: {:ok, []}

  defp extra_args(args) when is_list(args) do
    cond do
      not Enum.all?(args, &is_binary/1) ->
        extra_args(:invalid)

      shadow = Enum.find(args, &reserved_arg?/1) ->
        {:error,
         Error.validation("Pi extra_args cannot shadow managed options",
           provider: :pi,
           details: %{argument: shadow}
         )}

      true ->
        {:ok, args}
    end
  end

  defp extra_args(_args),
    do: {:error, Error.validation("Pi extra_args must be a list of strings", provider: :pi)}

  defp reserved_arg?(argument) do
    argument in @reserved_args or Enum.any?(@reserved_args, &String.starts_with?(argument, &1 <> "="))
  end

  defp value_type(value) when is_atom(value), do: "atom"
  defp value_type(value) when is_binary(value), do: "string"
  defp value_type(value) when is_list(value), do: "list"
  defp value_type(value) when is_number(value), do: "number"
  defp value_type(_value), do: "other"
end
