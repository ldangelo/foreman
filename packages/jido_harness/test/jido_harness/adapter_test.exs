defmodule Jido.Harness.AdapterTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Adapters.{Amp, Claude, CLIMapper, Codex, Gemini, Grok, JSONMapper, Kimi, OpenCode, Pi, Zai}
  alias Jido.Harness.{Error, Event, ProcessEvent, RequestResolver, RunRequest}

  test "Amp builds execute-mode streaming argv with resume and MCP options" do
    request =
      RunRequest.new!(%{
        prompt: "amp",
        provider_session_id: "thread-1",
        mcp_config: %{"server" => %{}},
        reasoning_effort: :high
      })

    assert {:ok, argv} = Amp.build_argv(request, %{labels: ["test"]})
    assert Enum.take(argv, 6) == ["threads", "continue", "thread-1", "--execute", "amp", "--stream-json-thinking"]
    assert Jason.decode!(hd(pairs(argv, "--mcp-config"))) == %{"server" => %{}}
    assert pairs(argv, "--label") == ["test"]
  end

  test "Claude builds print-mode streaming argv with sandbox and resume" do
    request =
      RunRequest.new!(%{
        prompt: "claude",
        provider_session_id: "session-1",
        reasoning_effort: :medium,
        approval_mode: :auto_edit,
        sandbox_mode: :workspace_write
      })

    assert {:ok, argv} = Claude.build_argv(request, %{})

    assert Enum.take(argv, 6) == [
             "--print",
             "--output-format",
             "stream-json",
             "--include-partial-messages",
             "--verbose",
             "--resume"
           ]

    assert pairs(argv, "--resume") == ["session-1"]
    assert pairs(argv, "--effort") == ["medium"]
    assert pairs(argv, "--permission-mode") == ["acceptEdits"]
    assert %{"sandbox" => %{"enabled" => true}} = argv |> pairs("--settings") |> hd() |> Jason.decode!()
    assert Enum.take(argv, -2) == ["--", "claude"]
  end

  test "Z.AI uses the official Claude Code endpoint without exposing its source API-key variable" do
    request =
      RunRequest.new!(%{
        prompt: "zai",
        model: "glm-5.2",
        env: %{"ZAI_API_KEY" => "integration-test-key", "KEEP_ME" => "yes"}
      })

    config = %{env: %{"CONFIGURED" => "yes", "ZAI_API_KEY" => "configured-key"}}
    assert {:ok, env} = Zai.resolve_env(request, config, %{})
    assert env["ANTHROPIC_BASE_URL"] == "https://api.z.ai/api/anthropic"
    assert env["ANTHROPIC_AUTH_TOKEN"] == "integration-test-key"
    assert env["API_TIMEOUT_MS"] == "2147483647"
    assert env["CONFIGURED"] == "yes"
    assert env["KEEP_ME"] == "yes"
    assert env["ZAI_API_KEY"] == nil
    assert env["ANTHROPIC_API_KEY"] == nil
    assert env["CLAUDE_AGENT_OAUTH_TOKEN"] == nil
  end

  test "Z.AI validates its endpoint and transport timeout before execution" do
    request = RunRequest.new!(%{prompt: "zai"})

    assert {:error, %Error{category: :validation, provider: :zai}} =
             Zai.resolve_env(request, %{}, %{base_url: ""})

    assert {:error, %Error{category: :validation, provider: :zai}} =
             Zai.resolve_env(request, %{}, %{api_timeout_ms: 0})
  end

  test "Gemini builds headless streaming argv and maps read-only to plan mode" do
    request = RunRequest.new!(%{prompt: "gemini", approval_mode: :auto_approve, sandbox_mode: :workspace_write})

    assert {:ok, argv} = Gemini.build_argv(request, %{})
    assert Enum.take(argv, 4) == ["--prompt", "gemini", "--output-format", "stream-json"]
    assert pairs(argv, "--approval-mode") == ["yolo"]
    assert "--sandbox" in argv

    read_only = RunRequest.new!(%{prompt: "gemini", sandbox_mode: :read_only})
    assert {:ok, read_only_argv} = Gemini.build_argv(read_only, %{})
    assert pairs(read_only_argv, "--approval-mode") == ["plan"]
  end

  test "Codex builds direct exec JSONL argv with resume and normalized controls" do
    request =
      RunRequest.new!(%{
        prompt: "codex",
        provider_session_id: "thread-2",
        reasoning_effort: :low,
        approval_mode: :prompt,
        sandbox_mode: :read_only,
        env: %{"HARNESS_TEST" => "yes"}
      })

    assert {:ok, argv} = Codex.build_argv(request, %{})
    assert Enum.take(argv, 4) == ["exec", "--json", "--sandbox", "read-only"]
    assert "approval_policy=\"on-request\"" in pairs(argv, "--config")
    assert "model_reasoning_effort=\"low\"" in pairs(argv, "--config")
    assert Enum.take(argv, -3) == ["resume", "thread-2", "codex"]
  end

  test "removed Codex SDK escape hatches are rejected" do
    assert {:error, %Error{category: :validation, details: %{key: :codex_options}}} =
             RequestResolver.resolve(:codex, %{prompt: "codex", provider_options: %{codex_options: %{}}})
  end

  test "Grok builds the documented headless argv without a shell" do
    request =
      RunRequest.new!(%{
        prompt: "grok prompt",
        model: "grok-code",
        provider_session_id: "session-3",
        max_turns: 2,
        system_prompt: "system",
        allowed_tools: ["Read", "Grep"],
        disallowed_tools: ["Bash"],
        approval_mode: :auto_edit,
        sandbox_mode: :read_only,
        reasoning_effort: :high
      })

    assert {:ok, argv} =
             Grok.build_argv(request, %{allow_rules: ["Bash(git *)"], deny_rules: ["Bash(rm *)"]})

    assert Enum.take(argv, 6) == [
             "--no-auto-update",
             "--no-alt-screen",
             "-p",
             "grok prompt",
             "--output-format",
             "streaming-json"
           ]

    assert pairs(argv, "--resume") == ["session-3"]
    assert pairs(argv, "--system-prompt-override") == ["system"]
    assert pairs(argv, "--tools") == ["Read,Grep"]
    assert pairs(argv, "--permission-mode") == ["acceptEdits"]
    assert pairs(argv, "--sandbox") == ["read-only"]
    assert pairs(argv, "--allow") == ["Bash(git *)"]
    assert pairs(argv, "--deny") == ["Bash(rm *)"]
    refute "--session" in argv
  end

  test "OpenCode maps session, attachments, reasoning, and approval to argv" do
    request =
      RunRequest.new!(%{
        prompt: "open prompt",
        model: "provider/model",
        provider_session_id: "open-session",
        attachments: ["one.png", "two.png"],
        reasoning_effort: :medium,
        approval_mode: :auto_approve
      })

    assert {:ok, argv} = OpenCode.build_argv(request, %{agent: "build", thinking: true})
    assert List.first(argv) == "run"
    assert List.last(argv) == "open prompt"
    assert pairs(argv, "--session") == ["open-session"]
    assert pairs(argv, "--file") == ["one.png", "two.png"]
    assert pairs(argv, "--variant") == ["medium"]
    assert "--auto" in argv
    assert "--thinking" in argv
    assert pairs(argv, "--format") == ["json"]
  end

  test "Kimi builds official print-mode argv and managed long-run environment" do
    request =
      RunRequest.new!(%{
        prompt: "kimi prompt",
        model: "k3",
        provider_session_id: "ses_123",
        add_dirs: ["../shared", "/tmp/extra"],
        reasoning_effort: :high,
        env: %{"KIMI_MODEL_API_KEY" => "integration-test-key"}
      })

    assert {:ok, prepared} = Kimi.prepare_request(request)
    assert prepared.env["KIMI_MODEL_NAME"] == "k3"
    assert prepared.env["KIMI_MODEL_API_KEY"] == "integration-test-key"
    assert prepared.env["KIMI_MODEL_THINKING_EFFORT"] == "high"
    assert prepared.env["KIMI_CODE_NO_AUTO_UPDATE"] == "1"
    assert prepared.env["KIMI_DISABLE_CRON"] == "1"
    assert prepared.env["KIMI_CODE_BACKGROUND_KEEP_ALIVE_ON_EXIT"] == "0"

    assert {:ok, argv} = Kimi.build_argv(prepared, %{skills_dirs: ["./team-skills"]})
    assert Enum.take(argv, 4) == ["-p", "kimi prompt", "--output-format", "stream-json"]
    assert pairs(argv, "--session") == ["ses_123"]
    assert pairs(argv, "--add-dir") == ["../shared", "/tmp/extra"]
    assert pairs(argv, "--skills-dir") == ["./team-skills"]
    refute "--model" in argv

    cached_request = RunRequest.new!(%{prompt: "cached", model: "configured-alias"})
    assert {:ok, cached_argv} = Kimi.build_argv(cached_request, %{})
    assert pairs(cached_argv, "--model") == ["configured-alias"]
  end

  test "Kimi maps its official assistant, tool, and resume JSONL records" do
    assistant = %{
      "role" => "assistant",
      "content" => "checking",
      "tool_calls" => [
        %{
          "type" => "function",
          "id" => "tc_1",
          "function" => %{"name" => "Shell", "arguments" => ~s({"command":"ls"})}
        }
      ]
    }

    assert [
             %Event{provider: :kimi, type: :output_text_delta, payload: %{"text" => "checking"}},
             %Event{
               provider: :kimi,
               type: :tool_call,
               payload: %{"call_id" => "tc_1", "name" => "Shell", "input" => %{"command" => "ls"}}
             }
           ] = Kimi.map_event(assistant)

    assert [
             %Event{
               provider: :kimi,
               type: :tool_result,
               payload: %{"call_id" => "tc_1", "output" => "file.py", "is_error" => false}
             }
           ] = Kimi.map_event(%{"role" => "tool", "tool_call_id" => "tc_1", "content" => "file.py"})

    assert [
             %Event{
               provider: :kimi,
               type: :provider_event,
               provider_session_id: "ses_123",
               payload: %{"type" => "session.resume_hint"}
             }
           ] =
             Kimi.map_event(%{
               "role" => "meta",
               "type" => "session.resume_hint",
               "session_id" => "ses_123",
               "command" => "kimi -r ses_123",
               "content" => "resume"
             })
  end

  test "Kimi rejects conflicting or unsupported normalized controls" do
    request = RunRequest.new!(%{prompt: "kimi", provider_session_id: "ses_123"})

    assert {:error, %Error{category: :validation, provider: :kimi}} =
             Kimi.build_argv(request, %{extra_args: ["--output-format=json"]})

    assert {:error, %Error{category: :validation, details: %{field: :approval_mode}}} =
             RequestResolver.resolve(:kimi, %{prompt: "kimi", approval_mode: :auto_approve})

    assert {:error, %Error{category: :validation, details: %{field: :max_turns}}} =
             RequestResolver.resolve(:kimi, %{prompt: "kimi", max_turns: 2})
  end

  test "Pi builds official JSON-mode argv and disables startup update telemetry" do
    request =
      RunRequest.new!(%{
        prompt: "pi prompt",
        model: "claude-sonnet-4-5",
        provider_session_id: "session-uuid",
        system_prompt: "system",
        allowed_tools: ["read", "grep"],
        disallowed_tools: ["bash"],
        attachments: ["prompt.md", "/tmp/image.png"],
        reasoning_effort: :high,
        env: %{"KEEP_ME" => "yes"}
      })

    assert {:ok, argv} =
             Pi.build_argv(request, %{
               model_provider: "anthropic",
               project_trust: :approve,
               extensions: ["./extension.ts"],
               skills: ["./skills/review"],
               no_context_files: true
             })

    assert Enum.take(argv, 2) == ["--mode", "json"]
    assert pairs(argv, "--provider") == ["anthropic"]
    assert pairs(argv, "--model") == ["claude-sonnet-4-5"]
    assert pairs(argv, "--thinking") == ["high"]
    assert pairs(argv, "--session") == ["session-uuid"]
    assert pairs(argv, "--tools") == ["read,grep"]
    assert pairs(argv, "--exclude-tools") == ["bash"]
    assert pairs(argv, "--system-prompt") == ["system"]
    assert pairs(argv, "--extension") == ["./extension.ts"]
    assert pairs(argv, "--skill") == ["./skills/review"]
    assert "--approve" in argv
    assert "--no-context-files" in argv
    assert Enum.take(argv, -3) == ["@prompt.md", "@/tmp/image.png", "pi prompt"]

    prepared = Pi.prepare_request(request)
    assert prepared.env["PI_SKIP_VERSION_CHECK"] == "1"
    assert prepared.env["PI_TELEMETRY"] == "0"
    assert prepared.env["KEEP_ME"] == "yes"

    assert {:ok, %{recipe: %{argv: ["install", "-g", "--ignore-scripts", "@earendil-works/pi-coding-agent"]}}} =
             Pi.install(%{}, dry_run: true)
  end

  test "Pi maps session, streaming, usage, and tool JSONL records" do
    assert [%Event{provider: :pi, type: :run_started, provider_session_id: "pi-session"}] =
             Pi.map_event(%{"type" => "session", "id" => "pi-session", "cwd" => "/tmp"})

    assert [%Event{type: :output_text_delta, payload: %{"text" => "hello"}}] =
             Pi.map_event(%{
               "type" => "message_update",
               "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hello"}
             })

    assert [%Event{type: :thinking_delta, payload: %{"text" => "considering"}}] =
             Pi.map_event(%{
               "type" => "message_update",
               "assistantMessageEvent" => %{"type" => "thinking_delta", "delta" => "considering"}
             })

    assert [
             %Event{type: :output_text_final, payload: %{"text" => "final answer"}},
             %Event{type: :usage, payload: %{"input" => 10, "output" => 2, "totalTokens" => 12}}
           ] =
             Pi.map_event(%{
               "type" => "message_end",
               "message" => %{
                 "role" => "assistant",
                 "content" => [%{"type" => "text", "text" => "final answer"}],
                 "usage" => %{"input" => 10, "output" => 2, "totalTokens" => 12}
               }
             })

    assert [
             %Event{
               type: :tool_call,
               payload: %{"call_id" => "tool-1", "name" => "read", "input" => %{"path" => "README.md"}}
             }
           ] =
             Pi.map_event(%{
               "type" => "tool_execution_start",
               "toolCallId" => "tool-1",
               "toolName" => "read",
               "args" => %{"path" => "README.md"}
             })

    assert [
             %Event{
               type: :tool_result,
               payload: %{"call_id" => "tool-1", "name" => "read", "output" => %{"text" => "contents"}}
             }
           ] =
             Pi.map_event(%{
               "type" => "tool_execution_end",
               "toolCallId" => "tool-1",
               "toolName" => "read",
               "result" => %{"text" => "contents"},
               "isError" => false
             })

    assert [%Event{type: :provider_event}] =
             Pi.map_event(%{
               "type" => "agent_end",
               "willRetry" => true,
               "messages" => [
                 %{"role" => "assistant", "stopReason" => "error", "errorMessage" => "temporary"}
               ]
             })

    assert [%Event{type: :run_failed, payload: %{"error" => "authentication failed"}}] =
             Pi.map_event(%{
               "type" => "agent_end",
               "willRetry" => false,
               "messages" => [
                 %{"role" => "assistant", "stopReason" => "error", "errorMessage" => "authentication failed"}
               ]
             })
  end

  defmodule ReplayProcessManager do
    @moduledoc false
    # Stands in for the process manager: the "process" is the list of process events `run_owner` carries,
    # what the CLI would have produced. What the run writes to the CLI's stdin goes to the calling process as
    # `{:stdin, line}`.
    def start_owned_process(_spec, events), do: {:ok, events}
    def stream_process(events), do: {:ok, events}
    def list_processes(_filters), do: [%{process_id: :replay, metadata: %{run_id: "run_replay"}}]

    def send_input(_process, line) do
      send(self(), {:stdin, line})
      :ok
    end
  end

  # The run's process is listed but gone by the time of the write (torn down between `list_processes/1` and
  # `send_input/2`): the real process manager refuses it with `{:error, :not_found}`. (A write into a stdin the run has
  # closed is not refused at all: erlexec ignores the data and the manager answers `:ok`.)
  defmodule RefusingProcessManager do
    @moduledoc false
    defdelegate start_owned_process(spec, events), to: ReplayProcessManager
    defdelegate stream_process(events), to: ReplayProcessManager
    defdelegate list_processes(filters), to: ReplayProcessManager

    def send_input(process, line) do
      if line =~ "extension_ui_response",
        do: {:error, :not_found},
        else: ReplayProcessManager.send_input(process, line)
    end
  end

  # No process of the run is alive any more.
  defmodule GonePiProcessManager do
    @moduledoc false
    defdelegate start_owned_process(spec, events), to: ReplayProcessManager
    defdelegate stream_process(events), to: ReplayProcessManager
    defdelegate send_input(process, line), to: ReplayProcessManager
    def list_processes(_filters), do: []
  end

  # pi can end its process (exit 0) without the record that ends a run (`agent_end` in json mode,
  # `agent_settled` in rpc mode). `Pi.run/2` fails such a run from the latest assistant turn it saw
  # instead of leaving it to be recorded as completed.
  describe "Pi.run/2 once pi has exited 0" do
    test "turns that all fail and no terminal record: the run fails with the provider's last error" do
      events =
        pi_run([
          stdout(%{"type" => "session", "id" => "pi-session"}),
          stdout(%{"type" => "turn_start"}),
          stdout(message_end(failed_turn("429 first"))),
          stdout(message_end(failed_turn("429 last"))),
          stdout(turn_end(failed_turn("429 last"))),
          process_event(:exited, nil)
        ])

      assert run_failed_errors(events) == ["429 last"]
      assert %Event{type: :run_failed} = List.last(events)
    end

    test "a failed turn without an error text fails the run with pi's default" do
      failed = %{"role" => "assistant", "stopReason" => "error", "content" => []}

      assert run_failed_errors(pi_run([stdout(message_end(failed)), process_event(:exited, nil)])) ==
               ["Pi request failed"]
    end

    test "a pi that reported no turn and no terminal record fails the run" do
      assert [error] = [process_event(:exited, nil)] |> pi_run() |> run_failed_errors()
      assert error =~ "no agent_end or agent_settled"
    end

    test "a turn that worked ends the run without a failure, with or without agent_end" do
      agent_end = %{"type" => "agent_end", "willRetry" => false, "messages" => [text_turn("done")]}

      for closing <- [[], [stdout(agent_end)]] do
        events =
          pi_run(
            [stdout(message_end(text_turn("done"))), stdout(turn_end(text_turn("done")))] ++
              closing ++ [process_event(:exited, nil)]
          )

        assert run_failed_errors(events) == []
        assert Enum.any?(events, &(&1.type == :output_text_final))
      end
    end

    test "the latest assistant turn decides, and records of other roles do not hide it" do
      retried = [stdout(message_end(failed_turn("429"))), stdout(message_end(text_turn("done")))]
      assert run_failed_errors(pi_run(retried ++ [process_event(:exited, nil)])) == []

      tool_result = %{"role" => "toolResult", "content" => [%{"type" => "text", "text" => "ok"}]}

      failed_last = [
        stdout(message_end(text_turn("work"))),
        stdout(message_end(failed_turn("429 last"))),
        stdout(message_end(tool_result)),
        stdout(%{"type" => "turn_end", "toolResults" => []})
      ]

      assert run_failed_errors(pi_run(failed_last ++ [process_event(:exited, nil)])) == ["429 last"]
    end

    test "a terminal record that already failed the run is not answered a second time" do
      agent_end = %{"type" => "agent_end", "willRetry" => false, "messages" => [failed_turn("authentication failed")]}

      events =
        pi_run([
          stdout(message_end(failed_turn("authentication failed"))),
          stdout(agent_end),
          process_event(:exited, nil)
        ])

      assert run_failed_errors(events) == ["authentication failed"]
    end

    test "the last line is decoded before the exit is judged" do
      unterminated = Jason.encode!(message_end(failed_turn("429 unterminated")))

      assert run_failed_errors(pi_run([process_event(:stdout, unterminated), process_event(:exited, nil)])) ==
               ["429 unterminated"]
    end

    test "a non-zero exit fails the run on its own, without asking about the turns" do
      events = pi_run([stdout(message_end(failed_turn("429"))), process_event(:failed, {:exit_status, 1})])

      assert run_failed_errors(events) == [inspect({:exit_status, 1})]
    end

    test "rpc mode: agent_settled after a failed final turn does not make the run a success" do
      events =
        pi_run(
          [
            stdout(message_end(failed_turn("429 live"))),
            stdout(%{"type" => "agent_settled", "aborted" => false}),
            process_event(:exited, nil)
          ],
          %{live_input: true}
        )

      # The settle itself fails the run (a terminal event), so the harness never goes idle on a failed turn.
      assert events |> Enum.map(& &1.type) |> Enum.filter(&(&1 in [:input_idle, :run_failed])) == [:run_failed]
      assert run_failed_errors(events) == ["429 live"]
    end

    # foreman-n0td6: the harness does not wait for pi to exit once it has the terminal event, and a pi that outlives
    # its closed stdin is stopped from the outside. No `:exited` record is replayed here, so `stream_end/1` is never
    # asked: only the settle can fail this run.
    test "rpc mode: agent_settled fails the run on its own, whatever pi does next (no exit is replayed)" do
      tool_turn = %{"role" => "assistant", "stopReason" => "toolUse", "content" => []}

      events =
        pi_run(
          [
            stdout(message_end(tool_turn)),
            stdout(message_end(failed_turn("[acp-proxy: the turn degenerated again after the continuation nudge]"))),
            stdout(%{"type" => "agent_end", "willRetry" => false, "messages" => [tool_turn]}),
            stdout(%{"type" => "agent_settled", "aborted" => false})
          ],
          %{live_input: true}
        )

      assert run_failed_errors(events) == ["[acp-proxy: the turn degenerated again after the continuation nudge]"]
      refute Enum.any?(events, &(&1.type == :input_idle))
    end

    test "rpc mode: a failed turn that a later turn recovered from does not fail the run at agent_settled" do
      events =
        pi_run(
          [
            stdout(message_end(failed_turn("429 live"))),
            stdout(message_end(text_turn("done"))),
            stdout(%{"type" => "agent_settled", "aborted" => false}),
            process_event(:exited, nil)
          ],
          %{live_input: true}
        )

      assert Enum.filter(events, &(&1.type in [:input_idle, :run_failed])) |> Enum.map(& &1.type) == [:input_idle]
      assert run_failed_errors(events) == []
    end

    test "rpc mode: an aborted agent_settled is not turned into a failure by the settle itself" do
      events =
        pi_run(
          [
            stdout(message_end(failed_turn("429 live"))),
            stdout(%{"type" => "agent_settled", "aborted" => true})
          ],
          %{live_input: true}
        )

      assert run_failed_errors(events) == []
      assert Enum.any?(events, &(&1.type == :input_idle))
    end

    # `track/1` wraps both mappers: in json mode `agent_settled` was only a provider event, so a failed last turn
    # followed by a settle is now a failed run there too. No exit is replayed: only the settle can fail it.
    test "json mode: agent_settled after a failed final turn fails the run as well" do
      events =
        pi_run([
          stdout(message_end(failed_turn("429 json"))),
          stdout(%{"type" => "agent_settled", "aborted" => false})
        ])

      assert run_failed_errors(events) == ["429 json"]
    end

    # run-4290a162: a pi extension wrote a BEL to stdout right before every `agent_end`, so the one record that
    # fails a run never decoded and only `agent_settled` (an idle, not an outcome) was left.
    test "rpc mode: an agent_end that does not decode (a BEL in front of it) does not hide the failed turns" do
      agent_end = %{"type" => "agent_end", "willRetry" => false, "messages" => [failed_turn("429 live")]}

      events =
        pi_run(
          [
            stdout(message_end(failed_turn("429 live"))),
            stdout(turn_end(failed_turn("429 live"))),
            process_event(:stdout, "\a" <> Jason.encode!(agent_end) <> "\n"),
            stdout(%{"type" => "agent_settled", "aborted" => false}),
            process_event(:exited, nil)
          ],
          %{live_input: true}
        )

      assert Enum.any?(events, &match?(%Event{type: :provider_event, payload: %{"decode_error" => _}}, &1))
      refute Enum.any?(events, &(&1.type == :input_idle))
      assert run_failed_errors(events) == ["429 live"]
    end

    test "stream_end/1 answers from what the stream revealed" do
      assert Pi.stream_end(:reported) == :ok
      assert Pi.stream_end(:turn_ok) == :ok
      assert Pi.stream_end({:turn_failed, "429"}) == {:run_failed, "429"}
      assert {:run_failed, message} = Pi.stream_end(:nothing)
      assert message =~ "no agent_end or agent_settled"
    end
  end

  # pi 1.5.0 (docs/rpc-extension-ui.md): a dialog method blocks pi until the client answers with an `extension_ui_response`
  # carrying the request's id; every other method is fire-and-forget. Nobody can answer in a headless run (run-ec9d1ce7,
  # run-552e1f41), so `Pi.run/2` answers each dialog `cancelled` on pi's stdin itself.
  @dialog_methods ["select", "confirm", "input", "editor"]
  @fire_and_forget_methods ["notify", "setStatus", "setWidget", "setTitle", "set_editor_text"]

  describe "Pi.run/2 answering pi's extension UI requests" do
    test "every dialog method is answered cancelled on pi's stdin, with the request's own id" do
      for method <- @dialog_methods do
        rpc_run([stdout(ui_request("req-#{method}", method))])

        assert [line] = Enum.filter(stdin_lines(), &(&1 =~ "extension_ui_response"))
        assert String.ends_with?(line, "\n") and not String.contains?(String.trim_trailing(line, "\n"), "\n")
        assert Jason.decode!(line) == %{"type" => "extension_ui_response", "id" => "req-#{method}", "cancelled" => true}
      end
    end

    test "the answer is recorded with what was asked and does not change how the run ends" do
      dialog = ui_request("req-1", "select", %{"title" => "Which extension do you mean?", "options" => ["a", "b"]})
      records = [stdout(message_end(failed_turn("429 live"))), stdout(dialog), process_event(:exited, nil)]

      events = pi_run(records, %{live_input: true})

      assert [%Event{type: :provider_event, provider: :pi, payload: payload}] =
               Enum.filter(events, &match?(%Event{payload: %{"kind" => "ui_request_cancelled"}}, &1))

      assert payload == %{
               "kind" => "ui_request_cancelled",
               "method" => "select",
               "request_id" => "req-1",
               "title" => "Which extension do you mean?"
             }

      # The dialog is neither a terminal record nor an assistant turn: the latest turn still decides the run.
      assert run_failed_errors(events) == ["429 live"]
    end

    test "fire-and-forget methods take no answer and stay unmapped provider events" do
      for method <- @fire_and_forget_methods do
        events = rpc_run([stdout(ui_request("req-#{method}", method))])

        assert Enum.filter(stdin_lines(), &(&1 =~ "extension_ui_response")) == []
        assert [%Event{payload: %{"mapped" => false}}] = ui_request_events(events)
        refute Enum.any?(events, &match?(%Event{payload: %{"kind" => "ui_request_cancelled"}}, &1))
      end
    end

    test "only an rpc-mode run answers: a json-mode pi has no stdin to answer on" do
      records = [
        stdout(ui_request("req-1", "select")),
        stdout(message_end(text_turn("done"))),
        process_event(:exited, nil)
      ]

      events = pi_run(records)

      assert stdin_lines() == []
      assert [%Event{payload: %{"mapped" => false}}] = ui_request_events(events)
    end

    test "an answer that cannot be written is recorded as unanswered and the run goes on" do
      for {process_manager, reason} <- [
            {RefusingProcessManager, ":not_found"},
            {GonePiProcessManager, ":not_running"}
          ] do
        events = rpc_run([stdout(ui_request("req-1", "input", %{"title" => "Name it"}))], process_manager)

        assert [%Event{payload: payload}] =
                 Enum.filter(events, &match?(%Event{payload: %{"kind" => "ui_request_unanswered"}}, &1))

        assert payload == %{
                 "kind" => "ui_request_unanswered",
                 "error" => reason,
                 "method" => "input",
                 "request_id" => "req-1",
                 "title" => "Name it"
               }

        assert run_failed_errors(events) == []
        refute Enum.any?(events, &match?(%Event{payload: %{"kind" => "ui_request_cancelled"}}, &1))
      end
    end
  end

  describe "pi auto_retry_end" do
    defp retry_end(success, extra \\ %{}),
      do: Map.merge(%{"type" => "auto_retry_end", "success" => success, "attempt" => 3}, extra)

    defp retry_start, do: %{"type" => "auto_retry_start", "attempt" => 1, "maxAttempts" => 3}
    defp settled, do: %{"type" => "agent_settled", "aborted" => false}

    defp exhausted_records(final_error) do
      [
        stdout(message_end(text_turn("done"))),
        stdout(retry_start()),
        stdout(retry_end(false, %{"finalError" => final_error})),
        stdout(settled()),
        process_event(:exited, nil)
      ]
    end

    test "retries spent after an earlier good turn fail the run with pi's final error (live input)" do
      events = pi_run(exhausted_records("429 spent"), %{live_input: true})

      assert run_failed_errors(events) == ["429 spent"]
      refute Enum.any?(events, &(&1.type == :run_completed))
    end

    test "retries spent after an earlier good turn fail the run with pi's final error (run mode)" do
      events = pi_run(exhausted_records("429 spent"))

      assert run_failed_errors(events) == ["429 spent"]
      refute Enum.any?(events, &(&1.type == :run_completed))
    end

    test "a retry that pi cancelled cancels the run instead of failing it" do
      events = pi_run(exhausted_records("Retry cancelled"), %{live_input: true})

      assert [%Event{payload: %{"reason" => "Retry cancelled"}}] = Enum.filter(events, &(&1.type == :run_cancelled))
      assert run_failed_errors(events) == []
    end

    test "an exhausted retry without a final error text fails with a default" do
      records = [stdout(retry_end(false)), process_event(:exited, nil)]

      assert run_failed_errors(pi_run(records)) == ["Pi retries exhausted"]
    end

    test "a retry that succeeds does not fail the run" do
      records = [
        stdout(message_end(text_turn("first"))),
        stdout(message_end(failed_turn("429 once"))),
        stdout(%{"type" => "agent_end", "willRetry" => true, "messages" => [failed_turn("429 once")]}),
        stdout(retry_start()),
        stdout(message_end(text_turn("second"))),
        stdout(retry_end(true)),
        stdout(%{"type" => "agent_end", "willRetry" => false, "messages" => [text_turn("second")]}),
        stdout(settled()),
        process_event(:exited, nil)
      ]

      events = pi_run(records, %{live_input: true})

      assert run_failed_errors(events) == []
      refute Enum.any?(events, &(&1.type == :run_cancelled))
    end
  end

  defp pi_run(process_events, provider_options \\ %{}, process_manager \\ ReplayProcessManager) do
    request = RunRequest.new!(%{prompt: "x", provider_options: provider_options})
    context = %{run_id: "run_replay", config: %{}, run_owner: process_events, process_manager: process_manager}

    assert {:ok, stream} = Pi.run(request, context)
    Enum.to_list(stream)
  end

  # An rpc-mode run of `records` that ends in a finished turn, so that nothing but the records under test can fail it.
  defp rpc_run(records, process_manager \\ ReplayProcessManager) do
    finished = [
      stdout(message_end(text_turn("done"))),
      stdout(%{"type" => "agent_settled", "aborted" => false}),
      process_event(:exited, nil)
    ]

    pi_run(records ++ finished, %{live_input: true}, process_manager)
  end

  defp ui_request(id, method, fields \\ %{}),
    do: Map.merge(fields, %{"type" => "extension_ui_request", "id" => id, "method" => method})

  defp ui_request_events(events),
    do: Enum.filter(events, &match?(%Event{payload: %{"type" => "extension_ui_request"}}, &1))

  # What the run wrote to pi's stdin (`ReplayProcessManager` sends each line to the test process), oldest first.
  defp stdin_lines(lines \\ []) do
    receive do
      {:stdin, line} -> stdin_lines([line | lines])
    after
      0 -> Enum.reverse(lines)
    end
  end

  defp run_failed_errors(events), do: for(%Event{type: :run_failed, payload: %{"error" => error}} <- events, do: error)

  defp process_event(type, data) do
    ProcessEvent.new!(%{
      process_id: "replay",
      sequence: System.unique_integer([:positive, :monotonic]),
      timestamp: "2026-11-06T00:00:00Z",
      type: type,
      data: data
    })
  end

  defp stdout(record), do: process_event(:stdout, Jason.encode!(record) <> "\n")
  defp message_end(message), do: %{"type" => "message_end", "message" => message}
  defp turn_end(message), do: %{"type" => "turn_end", "message" => message}

  defp text_turn(text),
    do: %{"role" => "assistant", "stopReason" => "stop", "content" => [%{"type" => "text", "text" => text}]}

  defp failed_turn(error),
    do: %{"role" => "assistant", "stopReason" => "error", "content" => [], "errorMessage" => error}

  test "Pi rejects conflicting sessions, unsafe credential argv, and unsupported controls" do
    session_request = RunRequest.new!(%{prompt: "pi", provider_session_id: "session-uuid"})

    assert {:error, %Error{category: :validation, provider: :pi}} =
             Pi.build_argv(session_request, %{continue: true})

    assert {:error, %Error{category: :validation, details: %{argument: "--api-key=secret"}}} =
             Pi.build_argv(session_request, %{extra_args: ["--api-key=secret"]})

    assert {:error, %Error{category: :validation, details: %{field: :approval_mode}}} =
             RequestResolver.resolve(:pi, %{prompt: "pi", approval_mode: :prompt})

    assert {:ok, %{approval_mode: :auto_approve, sandbox_mode: :unrestricted}} =
             RequestResolver.resolve(:pi, %{
               prompt: "pi",
               approval_mode: :auto_approve,
               sandbox_mode: :unrestricted
             })

    assert {:ok, read_only} = RequestResolver.resolve(:pi, %{prompt: "pi", sandbox_mode: :read_only})
    assert {:ok, read_only_argv} = Pi.build_argv(read_only, %{})
    assert pairs(read_only_argv, "--tools") == ["read,grep,find,ls"]

    assert {:error, %Error{category: :validation, details: %{field: :allowed_tools}}} =
             Pi.build_argv(%{read_only | allowed_tools: ["read", "bash"]}, %{})

    assert {:error, %Error{category: :validation, details: %{field: :sandbox_mode}}} =
             RequestResolver.resolve(:pi, %{prompt: "pi", sandbox_mode: :workspace_write})
  end

  test "CLI escape hatches cannot shadow normalized or harness-owned flags" do
    grok_request = RunRequest.new!(%{prompt: "grok", model: "normalized"})
    open_request = RunRequest.new!(%{prompt: "open", approval_mode: :auto_approve})

    assert {:error, %Error{category: :validation, details: %{argument: "--model"}}} =
             Grok.build_argv(grok_request, %{extra_args: ["--model", "shadow"]})

    assert {:error, %Error{category: :validation, details: %{argument: "--format=json"}}} =
             OpenCode.build_argv(open_request, %{extra_args: ["--format=json"]})
  end

  test "Grok maps text, thought, and unknown 1.0 stream records" do
    assert {[%Event{provider: :grok, type: :thinking_delta, payload: %{"text" => "checking"}}], _state} =
             CLIMapper.grok(%{"type" => "thought", "data" => "checking"}, %{})

    assert {[%Event{provider: :grok, type: :output_text_delta, payload: %{"text" => " hello"}}], _state} =
             CLIMapper.grok(%{"type" => "text", "data" => " hello"}, %{})

    assert {[], _state} = CLIMapper.grok(%{"type" => "text", "data" => ""}, %{})

    assert {[%Event{type: :provider_event, payload: %{"type" => "available_commands", "mapped" => false}}], _state} =
             CLIMapper.grok(%{"type" => "available_commands", "tools" => ["read_file"]}, %{})
  end

  test "Grok maps tool calls and terminal tool updates" do
    assert {
             [
               %Event{
                 type: :tool_call,
                 payload: %{
                   "name" => "read_file",
                   "input" => %{"target_file" => "README.md"},
                   "call_id" => "call-1"
                 }
               }
             ],
             _state
           } =
             CLIMapper.grok(
               %{
                 "type" => "tool_call",
                 "toolCallId" => "call-1",
                 "toolName" => "read_file",
                 "rawInput" => %{"target_file" => "README.md"}
               },
               %{}
             )

    assert {
             [
               %Event{
                 type: :tool_result,
                 payload: %{
                   "output" => %{"content" => "# Jido.Harness"},
                   "call_id" => "call-1",
                   "is_error" => false
                 }
               }
             ],
             _state
           } =
             CLIMapper.grok(
               %{
                 "type" => "tool_call_update",
                 "toolCallId" => "call-1",
                 "status" => "completed",
                 "rawOutput" => %{"content" => "# Jido.Harness"}
               },
               %{}
             )

    assert {[%Event{type: :tool_result, payload: %{"is_error" => true}}], _state} =
             CLIMapper.grok(
               %{"type" => "tool_call_update", "toolCallId" => "call-2", "status" => "cancelled"},
               %{}
             )
  end

  test "Grok emits changed usage once and keeps terminal session identity" do
    usage = %{
      "input_tokens" => 7,
      "output_tokens" => 2,
      "cache_read_input_tokens" => 5,
      "cache_creation_input_tokens" => 2
    }

    assert {[%Event{type: :usage, payload: %{"total_tokens" => 16}}], state} =
             CLIMapper.grok(%{"type" => "usage", "usage" => usage}, %{})

    assert {
             [
               %Event{
                 type: :run_completed,
                 provider_session_id: "session-1",
                 payload: %{"stop_reason" => "end_turn", "request_id" => "request-1"}
               }
             ],
             _state
           } =
             CLIMapper.grok(
               %{
                 "type" => "end",
                 "stopReason" => "end_turn",
                 "sessionId" => "session-1",
                 "requestId" => "request-1",
                 "usage" => usage
               },
               state
             )

    assert {[%Event{type: :usage, payload: %{"total_tokens" => 10}}, %Event{type: :run_completed}], _state} =
             CLIMapper.grok(
               %{"type" => "end", "stopReason" => "end_turn", "usage" => %{"input_tokens" => 8, "output_tokens" => 2}},
               state
             )
  end

  test "Grok maps cancellation and failure terminals" do
    assert {[%Event{type: :run_cancelled, provider_session_id: "session-2", payload: %{"stop_reason" => "cancelled"}}],
            _state} =
             CLIMapper.grok(%{"type" => "end", "stopReason" => "cancelled", "sessionId" => "session-2"}, %{})

    assert {[%Event{type: :run_failed, payload: %{"error" => "request failed"}}], _state} =
             CLIMapper.grok(%{"type" => "error", "message" => "request failed"}, %{})

    assert {[%Event{type: :run_failed, payload: %{"error" => "%{\"code\" => \"bad_request\"}"}}], _state} =
             CLIMapper.grok(%{"type" => "end", "stopReason" => "failed", "data" => %{"code" => "bad_request"}}, %{})
  end

  test "generic JSON mapping preserves unknown events and emits canonical terminals" do
    assert %Event{type: :output_text_delta, payload: %{"text" => "hello"}} =
             JSONMapper.map(:other, %{"type" => "delta", "text" => "hello"})

    events = List.wrap(JSONMapper.map(:opencode, %{"type" => "completed", "text" => "done"}))
    assert Enum.map(events, & &1.type) == [:output_text_final, :run_completed]

    assert %Event{
             type: :provider_event,
             payload: %{"type" => "new-event", "mapped" => false},
             raw: %{"type" => "new-event"}
           } =
             JSONMapper.map(:other, %{"type" => "new-event"})
  end

  test "Codex maps direct exec JSONL records into canonical events" do
    assert [
             %Event{type: :tool_call, payload: %{"name" => "exec_command"}},
             %Event{type: :tool_result, payload: %{"output" => "building", "is_error" => false}}
           ] =
             CLIMapper.codex(%{
               "type" => "item.completed",
               "thread_id" => "thread-1",
               "item" => %{
                 "type" => "command_execution",
                 "id" => "item-1",
                 "command" => "build",
                 "aggregated_output" => "building",
                 "exit_code" => 0
               }
             })

    assert [%Event{type: :file_change, payload: %{"diff" => "@@ -1 +1 @@"}}] =
             CLIMapper.codex(%{
               "type" => "turn.diff.updated",
               "thread_id" => "thread-1",
               "turn_id" => "turn-1",
               "diff" => "@@ -1 +1 @@"
             })

    assert [
             %Event{
               type: :plan_updated,
               payload: %{
                 "explanation" => "checking",
                 "plan" => [%{"step" => "test", "status" => :in_progress}]
               }
             }
           ] =
             CLIMapper.codex(%{
               "type" => "turn.plan.updated",
               "thread_id" => "thread-1",
               "turn_id" => "turn-1",
               "explanation" => "checking",
               "plan" => [%{"step" => "test", "status" => :in_progress}]
             })

    assert [%Event{type: :thinking_delta, payload: %{"text" => "reasoning"}}] =
             CLIMapper.codex(%{
               "type" => "item.completed",
               "thread_id" => "thread-1",
               "item" => %{"type" => "reasoning", "text" => "reasoning"}
             })
  end

  test "all requested providers publish a truthful default session transport" do
    expected = %{
      amp: :stream_json_resume,
      claude: :stream_json_resume,
      codex: :exec_jsonl_resume,
      gemini: :stream_json_resume,
      grok: :streaming_json_resume,
      kimi: :acp,
      opencode: :acp,
      pi: :rpc,
      zai: :stream_json_resume
    }

    Enum.each(expected, fn {provider, transport} ->
      {:ok, spec} = Jido.Harness.Registry.spec(provider)
      assert spec.default_session_transport == transport
      assert Enum.any?(spec.session_transports, &(&1.name == transport))
    end)

    refute Enum.any?(Codex.spec().session_transports, &(&1.name == :app_server))
  end

  defp pairs(argv, flag) do
    argv
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {^flag, index} -> [Enum.at(argv, index + 1)]
      _ -> []
    end)
  end
end
