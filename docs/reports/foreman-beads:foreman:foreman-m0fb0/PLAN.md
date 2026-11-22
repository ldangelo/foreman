Plan written. No code touched.

**Artifact:** `docs/reports/foreman-beads:foreman:foreman-m0fb0/PLAN.md` (269 lines; over the 200 soft target b/c most of it is literal code the implementer pastes).

**Verdict: real bug.** Evidence on `main` @ 6905638c:
- `grep -rn "stop_run_workers" packages/` → 0 hits. `WorkerSupervisor` has only `stop_worker/2` (:107) and `list_pids_for_run/1` (:149).
- `dispatcher.ex:641-667` (`handle_run_terminated/3`) + `:675-698` (`handle_run_stopped/3`) never touch `WorkerSupervisor`.
- `RunControl.cancel_agent/1` is a dead path here: `run_executor.ex:401` `RunControl.clear/1` in `terminate/2` wipes the ETS entry before the terminal projection event lands.

**Plan shape:**
1. new `Overwatch.StopReport` struct (`@enforce_keys [:run_id, :stopped, :unstopped]`, §5.1)
2. `WorkerSupervisor.stop_run_workers/1` over `list_pids_for_run/1` + `DynamicSupervisor.terminate_child/2`
3. dispatcher: `stop_run_workers_async/2` in detached Task, called for `@agent_killing_terminal_event_types` and in the `RunPaused` path; non-empty `unstopped` logged at `:error`
4. two new test files (unit + dispatcher `handle_info` with `Eventually.await` on pid death) written red first
5. doc edits named: `docs/user-guide.md` §6, `CLAUDE.md` ~:65

**Doc gate (plan phase):** no externally visible identifier added/removed/renamed by this phase — only a plan file. New internal module `ForemanServer.Overwatch.StopReport` and function `WorkerSupervisor.stop_run_workers/1` are Elixir-internal (no route/config key/env var/CLI verb/MCP tool); grepped `CLAUDE.md`, `README.md`, `docs/user-guide.md`, `docs/cli-reference.md` for `stop_worker`/`Overwatch` — hits are in CLAUDE.md:65 and user-guide §6, and the plan's Edit 6 updates exactly those two. No test run required (no code changed).