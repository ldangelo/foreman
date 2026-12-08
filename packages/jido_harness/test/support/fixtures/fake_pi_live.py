#!/usr/bin/env python3
"""Fake `pi --mode rpc` for streaming input.

Replays REAL records captured from pi (pi_live_input.jsonl, pi 1.3.0, produced by
docs/spikes/LS1/pi_raw.py; only the ~160 KB system-prompt message pair and `message_update`
deltas were dropped). Reads the `prompt` and `get_state` commands, then replays the recording;
after `tool_execution_start` it pauses STEER_WINDOW seconds, the window in which a test writes a
`steer` line, which is substituted into the recorded steer user message. Exits 0 on stdin EOF.

FAKE_PI_OUTCOME picks what the run ends in (default `steer`, the success above):
  error     pi_live_error.jsonl, REAL records of pi 1.4.0 whose provider call failed (HTTP 401):
            `agent_end` with `stopReason: "error"`, then `agent_settled`. The process then stays
            alive on its stdin like the real rpc CLI and exits 0 on EOF. With FAKE_PI_IGNORE_EOF=1
            it outlives the EOF too (an rpc CLI wedged in its own shutdown).
  steer_error  the `steer` run above, except that its last turn fails: the REAL `agent_end` of
            pi_live_error.jsonl (HTTP 401, `stopReason: "error"`) precedes `agent_settled`. A
            provider error after the steered work is done, the shape of the e2e hang.
  rejected  pi's answer to a `prompt` it cannot start (no API key for the model): a failed
            `response`, then silence, alive until stdin EOF.
  no_settle four assistant turns that all fail (HTTP 429, `stopReason: "error"`, no content), then
            NO `agent_end` and NO `agent_settled`, and the process exits 0 (nothing waits for stdin
            EOF). Without a terminal event the harness must fail the run, not complete it.
  exhausted the stream of run-4290a162 (pi 1.5.0, HTTP 429 retries spent): per attempt a failed
            turn and an `agent_end`, each behind a BEL that a global extension wrote to stdout (so
            no `agent_end` decodes), then `auto_retry_end` and `agent_settled`. Then it waits for
            stdin EOF like the real rpc CLI.
  omitted   foreman-n0td6 (run-3527ff6d): a tool-use turn succeeds, the next turn fails (billion-context's
            "the turn degenerated again after the continuation nudge", `stopReason: "error"`), and pi's
            `agent_end` (`willRetry: false`) leaves the failed attempt OUT of its `messages` (pi's
            `_omitRecoveryAttempt`), so no record names the error but the turn's own `message_end` and
            `turn_end`. Then `agent_settled`, then it waits for stdin EOF (ignoring it with FAKE_PI_IGNORE_EOF=1).
  silent    pi answers the `prompt` command and writes nothing else before exiting 0.
  ask       pi 1.5.0 with an extension whose `ask` tool raises dialogs (`ctx.ui.select`, `confirm`, `input`, `editor`).
            rpc mode has ctx.hasUI, so each one is an `extension_ui_request` that blocks pi until the client answers
            with an `extension_ui_response` of the same id (docs/rpc-extension-ui.md; the record shapes are those of
            real Foreman runs). Fire-and-forget requests (notify, setStatus, setWidget, setTitle, set_editor_text)
            come in between and take no answer. Blocks like pi does: nobody answering is a hang, which SIGALRM ends
            after FAKE_PI_ASK_DEADLINE seconds (default 60). The text of its final message is the JSON list of the
            `extension_ui_response` lines it was sent, in order."""
import json, os, queue, select, signal, sys, threading, time

here = os.path.dirname(os.path.abspath(__file__))
outcome = os.environ.get("FAKE_PI_OUTCOME", "steer")
recordings = {
    "steer": "pi_live_input.jsonl",
    "steer_error": "pi_live_input.jsonl",
    "error": "pi_live_error.jsonl",
    "rejected": None,
    "no_settle": None,
    "exhausted": None,
    "omitted": None,
    "silent": None,
    "ask": None,
}
if outcome not in recordings:
    sys.exit("fake_pi_live: unknown FAKE_PI_OUTCOME %r" % outcome)
records = [json.loads(l) for l in open(os.path.join(here, recordings[outcome]))] if recordings[outcome] else []
failed_end = next(
    (ev for ev in (json.loads(l) for l in open(os.path.join(here, "pi_live_error.jsonl"))) if ev["type"] == "agent_end"),
    None,
)
window = float(os.environ.get("STEER_WINDOW", "0.8"))
recorded_steer = "Reply with the word STEERED instead."
steer_text = recorded_steer

for line in sys.stdin:
    if json.loads(line).get("type") == "prompt":
        break

def emit(ev): print(json.dumps(ev), flush=True)

def wait_for_eof():
    # Like the real rpc CLI: it only shuts down when its stdin closes.
    for _ in sys.stdin:
        pass
    if os.environ.get("FAKE_PI_IGNORE_EOF") == "1":
        time.sleep(120)

ERR_429 = ('429 {"error":{"type":"rate_limit_error","code":"bili_throttle_hold",'
           '"stage":"forward","message":"upstream rate-limited 1 request per 60 seconds"}}')


def failed_turn_message():
    return {"role": "assistant", "content": [], "api": "anthropic-messages", "provider": "minimax",
            "model": "MiniMax-M2.7-highspeed", "stopReason": "error", "errorMessage": ERR_429,
            "usage": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0,
                      "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0}}}


if outcome == "no_settle":
    # The real pi gives up retrying and its process exits; nothing here waits for stdin EOF.
    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": True,
          "data": {"disposition": "started"}})
    emit({"type": "agent_start"})
    emit({"type": "turn_start"})
    emit({"type": "message_start", "message": {"role": "user", "content": [{"type": "text", "text": "prompt"}]}})
    for _ in range(4):
        emit({"type": "message_end", "message": failed_turn_message()})
    emit({"type": "turn_end", "message": failed_turn_message()})
    sys.exit(0)

def emit_behind_bel(ev):
    # A global pi extension rings the terminal bell on `agent_end` by writing to stdout, ahead of the record.
    print("\x07" + json.dumps(ev), flush=True)


if outcome == "exhausted":
    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": True,
          "data": {"disposition": "started"}})
    emit({"id": "foreman-get-state", "type": "response", "command": "get_state", "success": True,
          "data": {"sessionId": "01a1accc-1613-7793-ad8f-01f7fb9321e8"}})
    emit({"type": "agent_start"})
    for attempt in range(4):
        emit({"type": "turn_start"})
        if attempt == 0:
            user = {"role": "user", "content": [{"type": "text", "text": "prompt"}]}
            emit({"type": "message_start", "message": user})
            emit({"type": "message_end", "message": user})
        emit({"type": "message_start", "message": failed_turn_message()})
        emit({"type": "message_end", "message": failed_turn_message()})
        emit({"type": "turn_end", "message": failed_turn_message(), "toolResults": []})
        emit_behind_bel({"type": "agent_end", "messages": [failed_turn_message()], "willRetry": attempt < 3})
        if attempt < 3:
            emit({"type": "auto_retry_start", "attempt": attempt + 1, "maxAttempts": 3,
                  "delayMs": 2000 * 2 ** attempt, "errorMessage": ERR_429})
            emit({"type": "agent_start"})
    emit({"type": "auto_retry_end", "success": False, "attempt": 3, "finalError": ERR_429})
    emit({"type": "agent_settled", "aborted": False})
    wait_for_eof()
    sys.exit(0)

if outcome == "omitted":
    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": True,
          "data": {"disposition": "started"}})
    emit({"id": "foreman-get-state", "type": "response", "command": "get_state", "success": True,
          "data": {"sessionId": "01a251a8-8307-7225-9954-e41faff2846e"}})
    user = {"role": "user", "content": [{"type": "text", "text": "prompt"}]}
    tool_turn = {"role": "assistant", "stopReason": "toolUse",
                 "content": [{"type": "toolCall", "id": "call_1", "name": "bash", "arguments": {"command": "ls"}}]}
    degenerate = failed_turn_message()
    degenerate["errorMessage"] = "[acp-proxy: the turn degenerated again after the continuation nudge]"
    emit({"type": "agent_start"})
    emit({"type": "turn_start"})
    emit({"type": "message_start", "message": user})
    emit({"type": "message_end", "message": user})
    emit({"type": "message_start", "message": tool_turn})
    emit({"type": "message_end", "message": tool_turn})
    emit({"type": "turn_end", "message": tool_turn, "toolResults": []})
    emit({"type": "turn_start"})
    emit({"type": "message_start", "message": degenerate})
    emit({"type": "message_end", "message": degenerate})
    emit({"type": "turn_end", "message": degenerate, "toolResults": []})
    emit({"type": "agent_end", "messages": [user, tool_turn], "willRetry": False})
    emit({"type": "agent_settled", "aborted": False})
    wait_for_eof()
    sys.exit(0)

if outcome == "silent":
    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": True,
          "data": {"disposition": "started"}})
    sys.exit(0)

if outcome == "ask":
    signal.alarm(int(os.environ.get("FAKE_PI_ASK_DEADLINE", "60")))
    inbox = queue.Queue()
    answers = []

    def pump():
        for line in sys.stdin:
            inbox.put(line)
        inbox.put(None)

    threading.Thread(target=pump, daemon=True).start()

    def notice(request_id, method, **fields):
        emit({"type": "extension_ui_request", "id": request_id, "method": method, **fields})

    def dialog(request_id, method, **fields):
        notice(request_id, method, **fields)
        while True:
            line = inbox.get()
            if line is None:
                sys.exit("fake_pi_live: stdin closed while %s %s was unanswered" % (method, request_id))
            command = json.loads(line)
            if command.get("type") == "extension_ui_response":
                answers.append(command)
                if command.get("id") == request_id:
                    return command

    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": True,
          "data": {"disposition": "started"}})
    emit({"type": "agent_start"})
    emit({"type": "turn_start"})
    notice("ui-notify", "notify", message="extension loaded", notifyType="info")
    notice("ui-status", "setStatus", statusKey="ext", statusText="ready")
    emit({"type": "tool_execution_start", "toolCallId": "ask-1", "toolName": "ask",
          "args": {"question": "Which extension do you mean?"}})
    # Each fire-and-forget request is followed by a dialog: an answer the harness wrongly gave it would be on stdin
    # ahead of that dialog's answer, and so in `answers`.
    dialog("ui-select", "select", title="Which extension do you mean?", options=["notify.ts", "pi-yaml-hooks"])
    notice("ui-widget", "setWidget", widgetKey="ext", widgetLines=["asking"], widgetPlacement="aboveEditor")
    dialog("ui-confirm", "confirm", title="Proceed with notify.ts?", message="Nobody can answer this.")
    notice("ui-title", "setTitle", title="pi - asking")
    dialog("ui-input", "input", title="Name the extension", placeholder="notify.ts")
    notice("ui-editor-text", "set_editor_text", text="prefilled text")
    dialog("ui-editor", "editor", title="Edit the plan", prefill="Line 1")
    # What the `ask` tool of the ask-user pi extension returns to the model once its dialog is dismissed.
    cancelled = all(a.get("cancelled") is True for a in answers)
    reply = "User cancelled or provided no answer." if cancelled else "User answered: " + json.dumps(answers)
    emit({"type": "tool_execution_end", "toolCallId": "ask-1", "toolName": "ask", "isError": False,
          "result": {"content": [{"type": "text", "text": reply}]}})
    final = {"role": "assistant", "stopReason": "stop", "content": [{"type": "text", "text": json.dumps(answers)}]}
    emit({"type": "message_end", "message": final})
    emit({"type": "turn_end", "message": final, "toolResults": []})
    emit({"type": "agent_end", "willRetry": False, "messages": [final]})
    emit({"type": "agent_settled", "aborted": False})
    while inbox.get() is not None:
        pass
    sys.exit(0)

if outcome == "rejected":
    emit({"id": "foreman-prompt", "type": "response", "command": "prompt", "success": False,
          "error": "No API key found for minimax.\n\nUse /login to log into a provider via OAuth or API key."})
    wait_for_eof()
    sys.exit(0)

for ev in records:
    if ev.get("type") == "message_start" and ev.get("message", {}).get("role") == "user" and \
            ev["message"]["content"][0]["text"] == recorded_steer:
        ev = json.loads(json.dumps(ev))
        ev["message"]["content"][0]["text"] = steer_text
    if ev.get("type") == "queue_update" and ev.get("steering"):
        ev = dict(ev, steering=[steer_text])
    if outcome == "steer_error" and ev.get("type") == "agent_settled":
        emit(failed_end)
    emit(ev)
    if ev.get("type") == "tool_execution_start":
        deadline = time.time() + window
        while time.time() < deadline:
            ready, _, _ = select.select([sys.stdin], [], [], 0.05)
            if ready:
                cmd = json.loads(sys.stdin.readline())
                if cmd.get("type") == "steer":
                    steer_text = cmd["message"]
                    break
# agent settled: wait for stdin EOF like the real CLI, then exit 0
wait_for_eof()
