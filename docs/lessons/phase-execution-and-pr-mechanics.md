# Phase execution, AutoPR, timeouts, artifact/env contract, merge gate

> **Status (2026-11, jobsite retirement):** the jobsite dispatch door described in the paragraphs below (`/api/jobsites`, `Jobsite.run_async/1`, `JobsiteController`, `Jobsite.Template`, the prompt-to-template generator, the jobsite resume/steer paths) was retired; PR fixes are follow-up runs. The substrate (`ForemanServer.Exec.*`, formerly `ForemanServer.Jobsite.*`) is what workflow runs execute on. Read these entries as history; the current contract is CLAUDE.md §27 and `docs/plans/retire-jobsites.md`.


> Archived verbatim from the former monolithic `AGENTS.md` (2026-10-18) to keep the always-loaded agent context small. RunExecutor/Jobsite engine, `commit:`/`stack_pr:`/`timeout_minutes:`, AutoPR base-branch resolution, `FOREMAN_*` env contract, operator-only merge gate, remote Jobsite API.
> Section-number references inside (e.g. "section 4", "§5.4") point at the pre-split `AGENTS.md`; the §5 rules are summarised in `AGENTS.md` and full text is in `typed-boundaries-full.md`.

RunExecutor phase completion rules (these now live in `ForemanServer.Jobsite.Runners.Overwatch.wait_for_worker_result/4`, the wait every manifest phase goes through; `RunExecutor` itself holds no phase loop — see "Phase execution runs on the Jobsite engine" below): (1) A phase deadline bounds how long the executor waits for `{:worker_result, _}`; it does not invalidate a non-empty `{:ok, output}` success already in the mailbox — that success stays authoritative even if final lifecycle dispatch crosses the wall-clock deadline, while a queued error may still be rejected as `:worker_timeout`. (2) Every timeout return path MUST drain any `{:worker_result, _}` left in the mailbox before returning: `handle_info/2` has no such clause (no permissive catch-all, §5.2), so an undispatched result would be matched by the NEXT phase and committed as its artifact. (3) A worker that died without producing a result is always `:worker_died_no_result`, even past the deadline; `:worker_timeout` means "deadline elapsed, result unknown", never "crash" (§5.3).

**Phase execution runs on the Jobsite engine (cutover, 2026-10).** `RunExecutor` no longer walks phases itself. `handle_kickoff_ready/1` calls `run_phases/1`, which compiles the manifest's phases with `Workflow.Lowering.lower/2` into one `Jobsite.Program` and runs it on `Jobsite.Engine.run_program/3` with `Workflow.JobsiteObserver`; the executor's own state map is the observer's state and comes back in the engine's outcome. What was the per-phase loop is now: the engine's `:intent` check before each phase's FIRST step (`RunControl.intent/1`, pause/cancel between phases); `RunExecutor.phase_begin/3` (`phase.start` + the run's worktree, reused with `base_ref` refreshed on every phase after the first); `phase_launch/4` + the Overwatch runner (agent dispatch, `HeartbeatLease`, the wait); `ArtifactTemplate.write/5` (keeps the file the agent wrote, see "The artifact is the agent's own file" below); `enforce_required_file/4` (the `:gate` step); the engine's `:commit` step (`Jobsite.Git.commit_all/3`); `phase_finish/5` (`phase.complete`); and `step_failed/4` → `handle_phase_body_error/6` (pause commits partial work, cancel stops clean, otherwise `phase.fail`). `finish_phases/1` is the one place that still checks intent before `finalize_run/1`. A `bash:` phase, or a `command:` phase with no command, is now refused when the program is built — before any worktree exists — instead of mid-run. Deleted with the loop: `run_single_phase/3`, `handle_cast({:advance_to, _})` and the public `RunExecutor.advance_to/2`, `start_phase_at_index/2`, `execute_agent/4`, `dispatch_agent/5` (its pre-launch half is `prepare_agent_launch/5`), `wait_for_worker_result/4` (moved to the runner), `emit_phase_blocked/3`, and `Workflow.StepSequencer` (its halt-on-`:blocked`/`:failed` branch could never be reached: `phase_statuses` only ever holds `:completed`). Do not reintroduce a second phase loop: two live phase implementations is the duplication this cutover removed.

**Remote Jobsite API (`/api/jobsites`, 2026-10).** A second front-end onto `Jobsite.run_async/1`: scripts run on the CLIENT and call JSON routes on a running server (`JobsiteController`; `POST /api/jobsites`, `GET /api/jobsites[/:id]`, `POST /api/jobsites/:id/{pause,cancel,resume,merge}`). The body is validated by `Jobsite.Spec.from_json/2` — a string-keyed whitelist that rejects `on_event`/`reply_to`/`prompt_file`/`repo_path`/unknown keys and never mints atoms — so the server never evaluates caller code. `Jobsite.run_async/1` (and so the `202`) waits for the Executor's `started_notify` signal, sent right after `jobsite.start` is appended (for a spec `build_spec` refused: after the stub start AND its typed `jobsite.fail`), so the id is readable and a refusal already `failed` when the caller has it; the wait is bounded (30 s, then the id is returned anyway) and an Executor that exits first is `:jobsite_start_failed` (500) — see #664. Rules that must not be relaxed: (1) the routes sit behind `RequireAuthenticated`, which FAILS CLOSED (401 when no `:api_bearer_token` is configured) and, unlike `BearerAuth` on `/api` (also fail-closed since 2026-10-19, but with an `:api, allow_insecure_local` dev opt-in), has NO opt-in; (2) starting AND resuming (`POST /:id/resume` starts an executor too) also need `config :foreman_server, :jobsites, allow_remote_start: true` (exactly `true`, default off) (or `FOREMAN_JOBSITES_ALLOW_REMOTE_START=true`; `FOREMAN_JOBSITES_ALLOW_HOST_SANDBOX`, `FOREMAN_JOBSITES_AGENT_ENV_ALLOWLIST` (comma-separated) and `FOREMAN_API_OPERATOR_TOKEN` likewise — all read by `config/runtime.exs`, never in the test env, only when the variable is present) and is capped by `max_concurrent_jobsites` (default 3, counted from `Jobsite.Registry`; enforced atomically by `Jobsite.Supervisor`, which counts live executors and starts the child under one lock, so simultaneous requests cannot exceed it; start and resume both go through it); (3) `hooks.host.*` is FORBIDDEN (`:spec_hooks_forbidden`) because `Hooks.run_host/3` runs `sh -c` on the server — only `hooks.sandbox.*` is accepted; (4) the Docker sandbox bind-mounts the worktree and, for a linked worktree, the repo's whole git dir read-write at the SAME host path (the worktree's `.git` file points there; without it git fails in the container and agents `git init` an unrelated history) with `safe.directory` set only for those two paths (the sandbox path and the git dir; an unresolvable git dir fails sandbox creation as `:sandbox_create_failed` instead of mounting nothing) — so the agent can rewrite any ref in that repo; the sandbox defaults to `docker`, `host` only when `:jobsites, allow_host_sandbox: true`; `agent.env` is refused unless every key is in `:jobsites, agent_env_allowlist`; `agent.env` values are NEVER written to `JobsiteStarted` (they would sit in the event store in clear text), so a resumed jobsite runs without them — `approval_mode` IS persisted; (5) the repo is a registered `project_id`, never a client path; (6) every start/pause/cancel/resume/merge request, accepted or rejected, is recorded on the single stream `jobsite_audit:global` (`Aggregates.JobsiteAudit`, system-only command `jobsite.audit.record`, event `JobsiteRequestAudited`) with the TCP peer address — behind a proxy that is the proxy's address, the shared token has no per-user identity, and requests rejected by the auth plug (401) are not audited. `push: true` publishes the branch to the fixed remote `origin` after the commit and requires a `{"branch": name}` strategy (`:spec_push_requires_branch`); a failed push fails the jobsite with `:push_failed` and keeps the commits on the local branch. `push` is persisted on `JobsiteStarted` and the aggregate (`push?`) because resume rebuilds from events and is given no options — without that a resumed run silently skips its push. `Control.request/2` only writes an ETS intent and checks nothing, so the controller verifies a live executor before pause/cancel and `Jobsite.resume_async/1` verifies aggregate state before resuming (the Executor reports a rejected resume only to `reply_to`, which a background resume lacks). `Jobsite.merge_into/2` merges a COMPLETED jobsite's branch only into the branch currently checked out in the repo (caller names it; mismatch is 409) and reads `repo_path` from the event stream because the projection has none. Templates `basic`/`iterate`/`parallel` drive this API through the `foreman_client` package (`packages/foreman_client`, loaded with `Mix.install`; `:httpc` + OTP `:json`, needs OTP 27+; it is NOT copied into projects, so `foreman init` cannot leave a stale copy behind); `review`/`triage` still call `ForemanServer.Jobsite` directly under `mix run` because they drive a live sandbox the API does not expose.

**Prompt-to-template generator (`POST /api/jobsites/template`, foreman-hlp34, 2026-10).** `foreman jobsite template` asks `JobsiteController.template/2` -> `Jobsite.Template.generate/2` (`Template.Feature` reads the prompt, `Template.Script` renders `<name>.exs` and `prompts/<name>.md`) to author a runnable script for a prompt. It starts nothing and spends no credits, so it needs the token but neither `allow_remote_start` nor an audit record. Rules that must not be relaxed: (1) the completed spec is judged by `Jobsite.Spec.from_json/2` and by nothing else: there is no copy of the whitelist in the generator, the CLI or the script (the archived njd9 prototype, a client-side `Foreman.JobsiteSpec` of 1536 lines that was mostly a hand-written mirror of the whitelist, already omitted `bead_id` and did not know `repositories` was forbidden when it was looked at again); what is emitted is the map `from_json/2` accepted, never an edited copy. (2) `from_json/2` is the whitelist, not the server: `bead_id` existence is a controller check (`check_bead/1`), and the gates that live in the run path (`allow_remote_start`, the jobsite cap, the daily thread cap, the sandbox image, the agent's credentials in a docker sandbox, an `origin` for a push) are not whitelist rules, so the generator names them in the script header instead of simulating them. It never emits `bead_id` or `strategy: "head"` (a legal spec: `Docker.kind/0` is `:bind_mount`, so neither `from_json/2` nor the `:isolated`-kind check in `Worktree.create_sandbox/2` refuses it, and what a real docker run does with it was not exercised; but the agent would edit the project's checkout on the server in place, with no branch of its own to review, merge or push, and no keyword in a prompt should choose that) and refuses `hooks`, `agent.env` (a value would end up in a file), `bead_id`, `resume_session` and the rest as `:template_option_unsupported`. (3) What is inferred from free text may only be something that cannot widen what the script is allowed to do: the `host` sandbox, the provider and the model are explicit options only; every explicit option wins over the prompt (`push: false` vetoes an inferred push; keyword matching has no negation). (4) Every pattern in `Template.Feature` must be linear: an unbounded `.*` after `write a` took over a minute on 100 000 repetitions of `write a ` (the test `no pattern is quadratic on a hostile prompt` pins it). (5) The prompt is never written into the script (it is `File.read!`ed from `prompts/<name>.md`) and every spec value is written with `inspect/2`, so there is no quoting problem to get wrong; a test evaluates the script's `spec` literal and requires it to equal the validated spec, and a second reads `packages/foreman_client/lib/foreman/client.ex` and fails when the script calls a `Foreman.Client` function that module does not define (the prototype's script called `start_jobsite/2`, `stream_events/2` and `get_jobsite/2`, none of which exist). No model is called: the derivation is a deterministic keyword table.

**Jobsite and workflow share one engine, not one state model (post-cutover cleanup, 2026-10).** A workflow run is NOT a jobsite aggregate: it emits `run:`/`phase:` events and never `Jobsite*` events, so `/api/jobsites` cannot see workflow runs. What is shared is `Jobsite.Engine`, and the raw git primitives: `RunExecutor`'s pause-path commit is `Jobsite.Git.commit_all/3` (trailing `opts` defaults to `[]`; message `Foreman run <run_id> phase <index>`), its checkout-branch probe is `Jobsite.Git.current_branch/1`, and `VcsAdapter.Default`/`Workflow.Worktree` build `git worktree add` args via `Jobsite.Git.worktree_add_args/4` and delete branches via `Jobsite.Git.delete_branch/2`. Do not reintroduce a private commit/branch helper in `RunExecutor`. Deliberately NOT shared, because the behaviour differs: `VcsAdapter.Default` remove+prune (ignores prune failure, needs the raw exit code), its `create_worktree` rollback (prunes even when remove fails), its `.beads` `--no-cone` sparse exclude, `AutoPR`/`PhasePR` `git push` (their own failure handling; `Jobsite.Git.push` uses an explicit refspec and kills the push process tree), and `RunControl` vs `Jobsite.Control` (roughly 12 to 15 duplicated lines, counted by reading both modules: only `start_link`, the `:ets.new` in `init`, and `clear` match; the stored shapes differ, `RunControl` also tracks `harness_run_id`, and a shared owner module would cost as much as it removed, so do not re-attempt it). `Jobsite.BootRecovery` (started after `CommandRouter`, gated by `:start_jobsite_boot_recovery?`) pauses every non-terminal jobsite (candidates come from the event store's `jobsite:` streams, never the projection, whose failed boot replay falls back to an empty state) that has no live executor with reason `server_restart` (a jobsite that never provisioned a worktree is failed `executor_lost`); it NEVER resumes, because `agent.env` is not persisted and remote start is gated by `allow_remote_start`. Resume refuses such a jobsite up front: `Executor.check_resumable/1` (the one precondition shared by `Jobsite.resume/1`, `Jobsite.resume_async/2` and `Executor.resume/2`) returns `:not_resumable` (`409` over the API) for a jobsite with no `worktree_path`, before any executor starts, so `Executor.resume/2` never passes a nil `worktree_path` to `File.dir?/1`.

**The phase heartbeat lease is renewed by the worker's own id (foreman-rr7jm, 2026-10).** `Overwatch.Tracker` renews a lease on every `WorkerHeartbeat` via `HeartbeatLease.key_for(worker_id, run_id)`, and the worker id is the `wkr-...` string `Overwatch.start_phase/2` generates, not the run id. `Runners.Overwatch` used to register the mapping before launch as `(run_id, run_id)`, so every renewal missed: a phase that outlived the lease TTL (30 s when the phase has no `timeout_minutes:`) expired its own idempotency key to `ambiguous` (`HeartbeatLease: lease expired for key=...; marking ambiguous`) while the worker was alive and heartbeating, and the Tracker's unresponsive path could not find the key either. The runner now registers the mapping after `start_phase/2` returns, under the real worker id. Found by reading the server log of `scripts/e2e/claude_projects_flow.sh` (three expiry warnings in one green run); pinned by `jobsite/runners/overwatch_test.exs` (the key is `started` two TTLs into a heartbeating phase). Caveat kept visible: `HeartbeatLease.release/1` marks the key `completed` unconditionally, so a genuine expiry's `ambiguous` is overwritten when the runner's `after` block releases (tracked in foreman-vmmxk).

**Crash recovery after `kill -9` (2026-10).** Boot replay (`Dispatcher`, `ProjectionStore.subscribe(replay_existing: true)`) re-delivers `TaskDispatched` for a run the previous server left in flight. It used to start that run as a brand-new one, so `create_run_worktree` hit `git worktree add` on a path that already existed (`{:git_worktree_create_failed, 128, ... already exists}`). `Dispatcher.crash_resume_opts/2` now starts a non-terminal existing run with `resume_from:` (first unfinished phase), which reuses the persisted worktree via `rehydrate_resume_context/1`; an operator-paused run is not started at all. Replayed `RunPaused` events act only while the run projection is still `paused` (otherwise a finished steered run was re-paused, its slot/lease re-released and `had no active agent to cancel` logged on every boot). Agents run under erlexec (`{:group, 0}`, `:kill_group`): when only the BEAM dies, `exec-port` kills them (probed live). When `exec-port` dies too (`pkill -9 -f` on the repo path, OOM) the agent (`pi`, its `bash` tool in a separate process group, `sleep`) is re-parented to pid 1 and keeps editing the worktree. No pid is persisted, so `Workflow.OrphanReaper.reap/1` finds processes by cwd inside the worktree with ppid 1, then kills them and all descendants (TERM then KILL) before a resumed run (`RunExecutor`) or resumed jobsite (`Jobsite.Executor.resume/2`, `:orphan_agent_survived`) reuses the worktree. It needs `lsof`/`ps`; a failed scan is logged and the resume continues, a process surviving SIGKILL fails the resume. Recognised orphans are pid-1 children only (no subreaper support). A run that still starts fresh over a worktree already on disk (no `resume_from:`) no longer fails on that path either: `VcsAdapter.Default` reuses the worktree and `RunExecutor` reaps orphans in it first (`ready_worktree/3`, foreman-1lo2p; see `durable-execution-and-dashboard.md`).

**A jobsite resume continues the agent's session, so the session must be on record before the crash (foreman-cm8nv, 2026-10).** `Continue.` is only meaningful to an agent that still holds the conversation, and the original prompt is never persisted (only `prompt_digest`). The provider session id used to reach the aggregate only when an iteration FINISHED (`JobsiteIterationCompleted`), so a crash in the first iteration left none: the resume sent `Continue.` to a blank agent that found nothing to continue and the jobsite ended `completed` with the worktree untouched (a silent, empty success). Three pieces now close it. (1) `AgentRunner` takes an `:on_session` callback and a small watcher process that polls `Jido.Harness.Run.info/1` for the run's `provider_session_id` every 100 ms; the id is NOT in the event stream (pi's `session` line and claude's `system/init` are both mapped to `run_started`, which `Jido.Harness.RunWorker` folds into its own state and never streams), so a stream consumer cannot see it. The watcher only messages the calling process, which runs the callback from its own `wait/8` loop, so the record is ordered before the iteration's result; only a run that starts WITHOUT a session is watched. `Engine` hands the callback to the runner when the observer implements the optional `Observer.session_bound/4`; `Executor.Observer` and the resume path (`Executor.bind_session/3`) dispatch `jobsite.session.bind` -> `JobsiteSessionBound` (the command id carries the session id, so a different id for the same iteration is not dropped as a duplicate). A paused or cancelled run also keeps the session the harness had reported (`cancelled_result/4`). (2) `Executor.check_resumable/1`, the one pre-check every entry point shares, refuses a jobsite with no session as `:no_session` (HTTP `409`), and `Jobsite.steer/3` runs it BEFORE pausing a running jobsite so a steer that was bound to fail never costs the running agent. (3) `BootRecovery` fails such an orphan with `executor_lost` instead of pausing it as "resumable". What remains is the agent's first second (before its first event) or a provider that reports no session: refused, never run blindly. Tests that pause or kill a jobsite mid-iteration and then resume it must run an agent that reports its session first (`FAKE_AGENT_SESSION_FIRST`) and wait for it (`ForemanServer.TestSupport.JobsiteSession.await!/1`).

**Agent tool processes outlive their agent (foreman-zmhzw, 2026-10).** pi starts every bash tool command detached (a session and process group of its own), so the signals the harness sends to the agent's process group never reach it: after `run cancel`, `thread stop` or a graceful shutdown a `sleep 300` kept running, re-parented to pid 1, in a worktree nobody owned any more (`scripts/e2e/failure_injection.sh cancel-strays shutdown-strays` prints the `ps` rows). Two facts shape the fix. `Run.cancel/1` reports the run `:cancelled` as soon as it has SIGINTed the agent; the harness then escalates SIGTERM and SIGKILL on its own schedule (5 s apart by default), so the agent is still alive, and the tool process still its child rather than an orphan, when the executor learns of the cancel; `OrphanReaper.reap/1` (cwd inside the worktree AND ppid 1) only matches once the agent is gone. So every cancel exit waits first (`JidoHarness.Driver.await_exit/2`: the harness's own process registry by harness run id, bounded at 15 s) and then sweeps: `RunExecutor` at `stop_interrupted(:cancel)` and `finish_phases/1`'s cancel branch (`reap_cancelled_run_agents/1`: the run's primary and secondary worktrees), `Jobsite.AgentRunner` after a cancel intent plus `Jobsite.Executor.handle_interrupt(:cancel)` (before the diff capture and the discard). A `:head` jobsite is never swept: its cwd is the caller's own checkout, where unrelated orphans live (a tmux server started there would be killed). Pause is deliberately NOT swept at its exit, and does not wait: the executor must exit promptly or a manual `run.resume` right after the pause hits `already_started`; pause-time strays are reaped at resume (`reap_orphaned_agents/2`) as before, so a run cancelled while paused keeps them. A graceful shutdown cannot wait for anything: the harness kills agents only as it stops, after this application, and executors stopped with the tree may already have killed their agent's own group (leaving the tool processes re-parented to pid 1 where no sweep finds them by ancestry), so `Application.prep_stop/1` (before the tree stops) kills every live agent's whole process tree (`OrphanReaper.reap_trees/1`, descendants by ppid, wherever their cwd) while it is still parented. The reaper logs at most 160 characters of a command line: an agent's argv carries its whole prompt.

**Docker objects of a network policy: label them, sweep by label, give the sandbox its env (foreman-q8ufk, foreman-mr5b1, 2026-10).** Found live by `scripts/e2e/network_policy_flow.sh crash` and `hook-env` on a real docker host. (1) A `kill -9` with an allowlist jobsite in flight leaves THREE things: the `--internal` network, the sidecar and the sandbox container (`sleep infinity`, random name). The boot sweep only removed the sidecar by name, and `docker network rm` refuses while any container is attached, so the network and the sandbox stayed up forever (and a later resume's `network create` hit the leaked name). `NetworkPolicy` now labels the network, the sidecar and the sandbox container (`none` included, through the sandbox config's `:labels`) `foreman.owner=<digest of the event store's host/port/database>` + `foreman.jobsite=<id>`; both the cleanup fun and `sweep_orphans/1` find objects ONLY by those labels (containers first, then the network). The owner is what keeps one Foreman server's boot from sweeping another's live jobsites on the same docker host (the name-based sweep was host-global; concurrent e2e servers killed each other's sidecars, seen as `proxy egress attach failed` / "marked for removal"). Never list by name: a user's `foreman-jobsite-*` network or container is not Foreman's. Docker objects created before the labels existed are not swept (clean cutover). (2) The proxy variables went only into `config.env` -> `AgentRunner.merged_env` -> the agent's `--env-file`, so `hooks.sandbox.*`, `Sandbox.exec` and `docker exec` ran without them and a hook could not reach even an allowed host. The sandbox's `:env` is now the CONTAINER's environment (`docker run -e`, `Sandboxes.Docker.create/2`): `docker exec` inherits it and the agent's env-file layers on top. It is persisted with the sandbox config, so never a secret. Tests: `support/fake_docker.sh` is a stateful stand-in daemon (refuses `network rm` with a container attached, label filters, container env for `exec`), used by `network_policy_test.exs`, `docker_network_argv_test.exs` and `sandboxes/docker_env_test.exs`; the live proof is the full `network_policy_flow.sh` (`scope` and `crash` included).

**Session archive + automated review (`ForemanServer.Review.*`, 2026-10).** Two decoupled stages joined by an on-disk archive (`<repo>/.foreman/sessions/<run|jobsite>/<id>/`, layout in `docs/user-guide.md`). *Capture* writes plain files, no events: the jobsite door appends `RunResult.events` from `Jobsite.AgentRunner` (via `archive_dir` in the engine's `runner_opts`, set only for steps carrying `archive_spec`, so the workflow door never writes to `jobsite/`), `request.md` is written by `Engine` right after `Prompt.resolve` (byte-identical to what the agent saw), and `diff.patch` by `Executor.Observer` at the `:commit` step (the last point the worktree is guaranteed alive). The workflow door captures only the diff + manifest, as the FIRST statement of `RunExecutor.cleanup_run_worktree/2` (the one funnel for both terminal paths; by `RunCompleted` the worktree is already gone) and rebuilds the transcript at analysis time from `ProjectionStore.run_logs/1` — do NOT change `Overwatch`/`JidoHarnessWorker` result tuples for this (`Runners.Overwatch` and sibling clauses match `{:ok, binary}`). *Cancelled* work is archived and reviewed too (manifest `status: "cancelled"`), and it is never committed, so its diff is the WORKING-TREE diff against the base (`Jobsite.Git.diff/3`/`changed_files/3` with head `:worktree` run `git diff <base> --` and are pure reads; `Capture.do_put_diff/4` first calls `Git.mark_intent_to_add/1`, which marks the checkout's new files intent-to-add): uncommitted changes to tracked files and new untracked files are included (gitignored files are not). A failed mark (a held `index.lock`, a refused path) must never pass for a complete diff: `Capture` records it as a `capture_errors` entry for stage `intent_to_add` and still captures the tracked-file diff, which then omits the new files, so do NOT fold the marking back into `Git.diff/3`, where its failure could only be logged. A cancelled jobsite captures it in `Executor.handle_interrupt(:cancel)` just before `cleanup/3` discards the worktree. A cancelled workflow run never reaches `cleanup_run_worktree/2` (the worktree is retained), and `run.cancel` is recorded BEFORE its executor has actually stopped, so on `RunCancelled` the Analyzer first waits up to 30 s (polling `RunExecutorRegistry`) for the executor to exit and then calls `Capture.close_cancelled_run/1`, which builds the archive from the projections (`worktrees_for_run/1`); capturing earlier races the executor's own writes. `RunFailed` is the same race from the other side: `RunExecutor.emit_phase_failure/4` dispatches `run.fail` BEFORE `finalize_terminal_and_stop/2` reaches `cleanup_run_worktree/2`, so a failed run's archive does not exist yet when the event is projected and reviewing it at once records a permanent `undetermined`/`archive_missing`; the Analyzer therefore waits for the executor to exit (same 30 s bound) and adds no capture of its own, because the executor writes that archive. `RunCompleted` is deliberately never waited for: `finalize_run/1` captures before `run.complete` and the executor then stays alive, so the wait would always run to its timeout (`analyzer_test.exs` pins both). The Analyzer also runs at most one analysis per subject (`in_flight`, released on the task's `:DOWN`): the recorded review is the durable guard but is written after the bead comment and the gap beads, so a duplicate terminal event arriving mid-analysis would otherwise repeat both. It reads events at one boundary, `event_type/1` + `unwrap_data/1`, which normalise the type and the payload to atom-keyed `run_id`/`jobsite_id` from an explicit whitelist (both key conventions are read there and nowhere else, and no atom is minted from event data), so `handle_event/2` and `subject_from_event/2` take atom-keyed payloads and projections are read with plain atom keys. *Analysis* is `Review.Analyzer` (subscribes with `replay_existing: false`; reacts to exactly the six terminal events `RunCompleted`/`RunFailed`/`RunCancelled`/`JobsiteCompleted`/`JobsiteFailed`/`JobsiteCancelled`) → `Review.Evaluator` (swappable behaviour; production = `Evaluator.Agent` over `DetachedRun`, `sandbox_mode: :read_only`, strict JSON parsing, a reviewer may never return `undetermined`; the prompt (`priv/review/analysis_prompt.md`) scopes the grade to the diff's content, so push/merge/PR/main-branch outcome is never a gap and other branches/remotes are not inspected) → `analysis.{json,md}` → `Review.BeadSink` → `review.record`/`ReviewRecorded` (stream `review:<kind>:<id>`, idempotent by `command_id`; a failed evaluation is still recorded as `undetermined` + `error_code`). Bead step: comment on the source bead, then one `foreman-exec` + `foreman-gap` bead per gap (cap `:max_gap_beads`). Loop guard: the review event log — a bead is a gap bead if an earlier recorded review filed it (`ProjectionStore.gap_bead?/1`), so no `br show` is needed — and such a source bead gets no gap beads. That guard is the ONLY thing stopping gap-of-gap-of-gap: `BeadsWatcher.foreman_tag?/1` tests `is_map(agent_context)` but `br` round-trips `agent_context` as a JSON *string*, so it does not skip Foreman-created beads — which is what makes gap beads dispatchable at all; `beads_watcher_gap_bead_test.exs` pins this, so "fixing" `foreman_tag?/1` fails loudly rather than silently disabling gap dispatch. Run bead ids come only from task ids of the form `beads:<project>:<bead>` (`Capture.bead_id_for_task/1`); the bead step needs `bead_id` AND `project_id`; a jobsite without `project_id` is still reviewed (`ReviewRecorded.project_id` is nullable, `BeadSink.publish/2` returns a `BeadSink.Result` whose note is `no project_id: bead step skipped`). Transcript lines are `{type, timestamp, text, stream}` and are redacted via `Jido.Harness.Redaction` in `Archive.encode_line/5` (shared by the evaluator transcript and run logs). Known limits: a review is write-once per subject (a recorded `undetermined` is never retried), the Analyzer does not replay history on boot, `:pi` surfaced zero text events in a smoke test, and operators should gitignore `.foreman/sessions/`; a workflow transcript is the bounded, redacted run log (truncation is recorded in the manifest); a hanging or cancelled iteration produces no `RunResult`, so its in-flight output is missing from the transcript (the run itself is still archived and reviewed).

Workflow note — PR behavior (corrected 2026-08-26): this file previously said
PR/merge is controlled by phase-level `checkpointPr: true` plus explicit
`create-pr`, `pr-wait`, and `merge` phases. **This codebase implements none of
that.** No module reads `checkpointPr`, and nothing dispatches a `builtin: true`
phase — zero matches across `packages/foreman_server` and `packages/foreman_cli`.

That syntax *does* appear in stale workflows sitting in the installed runtime
catalog (`~/.foreman/workflows/`: `default.yaml`, `feature.yaml`, `task.yaml`,
`epic.yaml`, `bug.yaml`), left over from an earlier implementation. They are not
executable here: `Workflow.Validator.validate_phase/2` requires every phase to
declare `command`, `prompt`, or `bash`, and those `builtin: true` phases declare
none, so loading one fails with `{:missing_phase_action, index}`. Presence in
that directory is not evidence a mechanism works — the supported set is
`packages/foreman_server/priv/defaults/workflows/`. Do not author `builtin`,
`checkpointPr`, `create-pr`, `pr-wait`, or `merge` phases, and do not dispatch
those stale workflows.

**`commit:`, `stack_pr:`, and `timeout_minutes:` are phase-level fields; top-level PR/merge tags
remain unsupported.** `commit: true` (the default when the key is absent)
commits the phase's work when the phase completes; `commit: false` DEFERS it,
leaving the changes in the worktree for a later phase's commit to absorb, which
is how several phases are batched into one commit. `stack_pr: true` requests a
phase PR record after that phase's commit decision, targeting the recorded run
base branch from the same Foreman run branch. Absent or false preserves default
final-AutoPR behavior. `PhaseSpec.@fields` plus `commit`/`stack_pr`, plus the
workflow-level `worktree:` block (`enabled`/`base`/`branch`/`path`/`cleanup`),
is the complete declarable vocabulary. `approval_mode:` is a phase field
(`default | prompt | auto_edit | auto_approve`, validated by
`Interpreter.validate_phase_approval_modes!/2`) that `RunExecutor` appends to the
agent's `driver_opts`. Left unset, Claude runs in its interactive permission mode
and cannot write headlessly; such a phase now FAILS with
`{:permission_denied, [tool_names]}` (from the structured `permission_denials` in
the harness result, `JidoHarness.RunResult.normalize/1`) instead of completing
with no changes. `{task.projectReportsDir}` resolves against the run worktree,
then the task's working directory, then the registered project path — never the
server's cwd. `timeout_minutes:` (alias `timeoutMinutes:`) is a
non-negative integer phase execution timeout in minutes. When the key is
present — `0` included — it is authoritative and nothing below overrides it:
`RunExecutor` passes `timeout_ms: :infinity` for `0` and
`timeout_ms: minutes * 60_000` for a positive value (`phase_timeout_opts/1`).
An ABSENT key passes no override at all, so the deadline resolves through
`FailurePolicy.resolve/2` precedence, high → low:

1. Per-call `opts` — only present keys override; this is where a phase's
   `timeout_minutes:` lands.
2. Per-task-type app config: `:foreman_server, :agent_runtime,
   :failure_policies[task_type][:timeout_ms]`.
3. App-config default: `:foreman_server, :agent_runtime, :default_timeout_ms`.
4. Built-in `@default_timeout_ms`, which is `:infinity`
   (unattended-run-control, 2026-09) — not a 60-second/30-minute ceiling.

`failure_policy.ex:67-83` is the source of truth for that order; the bundled
workflows no longer declare `timeout_minutes:` at all, so an absent-timeout
phase has no wall-clock deadline in normal operation. Declare a positive
`timeout_minutes:` to opt a specific phase back into a deadline; app-config
`failure_policies` can still pin one per task type.

**A live 30-minute ceiling on a phase that declares no `timeout_minutes:` has
no identified cause (foreman-4uj5, 2026-09-18); do not assert one here.** The
stale-pre-#510-server story was the initial hypothesis, and the obvious form of
it is FALSIFIED: the pre-#510 built-in default a stale BEAM would have retained
was `60_000` ms, not `1_800_000`, and the run in question dispatched ~12 h after
#510 merged from a checkout — and an installed runtime workflow
(`~/.foreman/workflows/prd.yaml`) — whose `coderabbit-review` phase declares no
`timeout_minutes:`. The pre-#510 `packages/foreman_server/config/{dev,prod}.exs` block
that did set `default_timeout_ms: 1_800_000` is still a plausible path for a
long-lived BEAM started before #510 — but prove it against the live process
first: read its `:foreman_server, :agent_runtime` app env and the
`timeout_minutes:` in the workflow copy it actually loaded. The only other
`1_800_000` in `lib/` is `StallPolicy`'s opt-in messaging-stall threshold, which
emits `RunFlaggedStuck`, not `:worker_timeout`.
`Interpreter` and `PhaseSpec` still contain zero top-level `pr`, `merge`, or
`checkpoint` keys.

**Deferral is rejected at LOAD time in exactly ONE case — the one the manifest
alone makes unsatisfiable — and warned about at run terminal in the case whose
consequence is merely invisible.** `Interpreter.validate_commit_cleanup!/3`
refuses a manifest whose work no phase will ever commit when
`worktree.cleanup` is `always` or `on_success`: both modes delete the run's
worktree, so the deferred changes are destroyed with no branch and nothing for
`AutoPR` to propose. Absent `cleanup:` is `never`, matching
`RunExecutor.worktree_cleanup/1` — reading it as `always` would refuse nearly
every deferring manifest, since most declare no `worktree:` block at all.

Under `cleanup: never` the same manifest LOADS, and `RunExecutor`'s
`warn_uncommitted_work/1` logs at run terminal instead, naming the deferring
phase. It reads the phases that actually EXECUTED, not the manifest, so a run
that fails before the absorbing phase still warns — an end-of-manifest check
would see a committing phase that never ran and report no problem.

**This passage previously described TWO load-time refusals; both claims are
now wrong, and the way they were wrong is the point.**

1. **A `requiredFile:` phase reached with work pending** was refused because
   `PlanContext.discover_document/3` unions "committed since `base_ref`" with
   "uncommitted in the working tree", so a non-committing predecessor's files
   read as the successor's own new document — the gate passes while attributing
   one phase's document to another. That hazard is REAL and still exists. The
   refusal was the wrong response to it: it made deferral and discovery mutually
   exclusive, so the phase immediately before a gated phase could never defer —
   exactly the batching the tag exists to provide, and the shape `plan` and
   `prd` want. Mis-attribution is a property of what discovery SCOPES; a
   load-time veto on manifest shape cannot fix it, and the PRD excludes the
   mechanism by Non-Goal.
2. **Work still pending after the last phase** was refused unconditionally.
   `AutoPR` genuinely counts commits only, so such a run produces no PR — but
   that is a reason to make the absence attributable, not to forbid the
   manifest. The unconditional raise could not distinguish an operator mistake
   from a workflow that deliberately stages changes in a retained worktree for
   human review, and so made the latter inexpressible.

The general rule both corrections express is the PRD's design principle:
**refuse what cannot be honoured, warn where the consequence would merely be
invisible.** Do not re-add a load-time veto on a manifest that a retained
worktree makes perfectly satisfiable.

`CommitDeferral.pending_phase/1` (manifest string keys) and
`pending_phase_spec/1` (normalized `PhaseSpec` atom keys) are two entry points
over one shared fold. That is deliberate, not duplication: the loader and the
executor genuinely hold different shapes, and a
`Map.get(m, :commit) || Map.get(m, "commit")` hedge would leave neither
boundary owning the convention (§5.4). The shared fold is what guarantees the
refusal and the warning cannot disagree about what "pending" means. The pending
flag CLEARS on a committing phase rather than latching, so
`false → true → requiredFile` is valid; among consecutive deferrals it reports
the EARLIEST index, because the operator needs where the uncommitted run begins.

`RunExecutor.phase_commits?/1` matches `true | false | nil` totally rather than
testing truthiness, so a value that somehow bypassed
`validate_commit_value!/3` raises instead of being coerced — the string
`"false"` is truthy and would otherwise commit while the manifest said not to.

Ensemble-skill stacked branches remain separate from Foreman's one-run-branch
model. `stack_pr: true` does **not** create per-phase head branches or a true PR
stack: every tagged phase uses the same run head/base pair, so GitHub usually
has one open PR that later tagged phases reuse and whose diff is cumulative from
the run base. Closed matching PRs are typed failures. No-op phase PR records
(`head` not ahead of `base`) do not suppress final AutoPR; created/reused phase
PR records do. `TRD-2026-3d41f677` is still explicit: "Do not add top-level
workflow `merge:` or `pr:` fields."

`auto_pr/1` is still final-run behavior from `finalize_run/1`; it is skipped
when durable phase PR records already represent the run. `AutoPR.maybe_create_pr/1`
takes a fixed context (`run_id`, `base_branch`, `head_branch`, `artifact_path`,
`cwd`, optional task metadata and optional `pr_body_headings`) and derives title and body itself; there is
no declarable title, body, draft, reviewer, or label. For task-backed final
AutoPRs, `RunExecutor` passes the task title and description, and AutoPR uses
those exact strings as the GitHub PR title and body, unless the project sets
`pr_body_headings`: the title is still the task title and `Workflow.PrBody` builds the
body from those headings (the task, the run's commits and the phase artifact). A task title/description
that is present but blank or non-string is a typed metadata error before the
branch is published; a field the task never set is omitted from the context, so
a title-only task (no description) falls back to the generated title/body
rather than failing. For no-task runs AutoPR preserves the legacy generated
title/body; only the generated-body path and the `pr_body_headings` template append the
`ForemanServer.Workflow.ReviewFindings` section `## Review findings (the review
agent's report)` (an artifact with no valid findings block gets the section too, worded
as not a clean review). Phase PRs keep their separate body behavior; their title starts from the same
source as the final AutoPR title — the run's task title — but falls back
differently: the first conventional-commit subject among the run's own commits,
else the legacy `feat(phase): <phase>` form.
Foreman commits with a fixed message, its own author
identity, and `--no-verify`; only WHETHER a phase commits and whether it asks
for a phase PR record are declarable.

The real mechanism is `ForemanServer.Workflow.AutoPR.maybe_create_pr/1`, called
from `RunExecutor.finalize_run/1` after the task provider confirms completion.
It derives the PR from run state rather than from agent output: the head branch
comes from `state.last_worktree.branch` (retained by
`RunExecutor.remember_worktree/2`), which since the move to one worktree per run
is the run's single branch `foreman/<run_id>` rather than the last of N
per-phase branches. The decision is gated on
`git rev-list --count <start>..<head> > 0` (`<start>` is the `base_ref` the run's
worktree was cut from, else the base branch name), the branch is published with
`git push -u origin <head>`, and only then does it shell out to `gh pr create`.
A `FOREMAN_BRANCH=<branch>` line in the final artifact is still honoured as an
override for a skill that manages its own branch, in exactly one form
(`AutoPR.branch_override/1`): the whole line, at column 0 (trailing whitespace and
a CR are ignored), outside any code fence (`ReviewFindings.unfenced_lines/1`, the
rule the findings markers use), naming a valid git branch (`git check-ref-format
--branch`, plus a refusal of a leading `+`, which `git push` reads as a forced
refspec, and of text that is not UTF-8). The artifact is the agent's whole report
(foreman-7qxyk), so the same text anywhere else (a sentence, an inline code span, a
list item or quote, an indented line, a quoted diff, a fence) is a mention and
retargets nothing; before foreman-0a8k0 the first `~r/FOREMAN_BRANCH=(\S+)/` match
anywhere named the PR's head. A declaration that cannot be honoured is an error,
never a fallback to the run's own branch: `{:invalid_branch_override, name,
reason}` (not a valid branch name; `reason` names the rule) or
`{:ambiguous_branch_override, first, second}` (two different names; the same name
twice is one). `resolve_head_branch/1` hands it to every caller: `maybe_create_pr/1`
opens no PR, `reviewed_head/1` records no findings and `signal_pr_ready/2` (the
merge gate's `run.pr.ready`) signals nothing, and the reason is logged at `error`.
The operator's Create PR builds its context without the artifact, so it still
opens the run's own branch. No ensemble skill emits the marker today: its
`--foreman` mode of August 2026 told the agent to `print "FOREMAN_BRANCH=<branch>"`
(then `FOREMAN_SHA=`, `FOREMAN_COMPLETE=true`) as plain own lines, and the current
sources no longer carry that (the installed `ensemble-implement-trd` under
`--foreman` creates no branch or PR: Foreman owns them). Failures log at `error`.

This replaced a design that **could never land a PR**: it required a
`FOREMAN_COMPLETE=true` handoff marker that nothing in the repository emitted,
so `maybe_create_pr` always returned `:noop` at `info` level while the run
reported success, with zero test coverage. Deriving the handoff from run state
is strictly more robust than depending on an agent to print exact lines.

**The PR base is the branch the run's work was cut from, and there is no
default.** `RunExecutor.remember_run_base_branch/1` records it once, when the
run's FIRST phase starts, as `git symbolic-ref --quiet --short HEAD` of
`vcs_working_directory/1` — the same checkout AutoPR later runs `git rev-list`,
`git push`, and `gh pr create` in. `resolve_run_base/3` later fetches that
RECORDED branch from `origin` (`Exec.Git.fetch_remote_tip/3`: one branch, a
120 s fetch deadline, a 30 s `ls-remote` probe after a failed fetch) and gives
the run worktree its `base_ref` (the worktree is PINNED to that commit; it does
not supply it), so the branch name and the base commit describe one repository
state — the recorded branch, at the tip `origin` serves for it. Fetches into one
checkout are serialized (`:global.trans` keyed by the checkout's path): two
concurrent `git fetch` runs into one checkout fail on the remote-tracking ref's
lock, and a failed fetch is exactly what degrades a run to a stale base. When
`origin` gives no tip the run is cut from the LOCAL tip of the same branch,
never from `HEAD` (which can be another branch than the PR targets). A checkout
with no `origin` remote, a supported shape with nothing to go stale, logs at
info (`run_executor.origin_base`, outcome `local_only`) and records nothing; an
unreadable remote or a failed fetch logs a warning and records an inbox note on
the run (`origin-base-<run_id>`, read with `foreman_inbox_get`). That a
remote-less checkout does not fail the run is a deliberate departure from the
bead's "remote absent → typed error" (foreman-y2zoc), an operator decision:
flipping it is one clause in `origin_base/4`. Three failures stay typed and are
never guessed past: `{:origin_base_missing, remote, branch}` (`origin` answers
and lacks the branch), `{:local_base_branch_unresolvable, branch, repo_path,
reason}` (cut locally, but the checkout has no such local branch) and
`{:run_base_branch_unresolvable, reason}` (no recorded base branch and the
checkout is on none; `reason` is the `{:checkout_branch_unresolvable, ...}`
described below). AutoPR, PhasePR and `run.pr.create` count the run's commits
from the worktree's recorded `base_ref` (the commit it was cut from) and from
the base branch NAME only when none was recorded: a range from the name of a
`main` that is behind the fetched tip would count the origin's commits as the
run's own work. The recorded base branch
is latched on key presence, so an operator switching branches mid-run cannot
retarget the PR, and it does not hang off `remember_worktree/2` — a workflow
declaring `worktree: enabled: false` provisions no worktree yet can still land
a PR through the `FOREMAN_BRANCH` override. `symbolic-ref` is deliberate:
`rev-parse --abbrev-ref HEAD` prints the literal `HEAD` on a detached checkout,
which `gh pr create --base` would accept as a ref name.

`plan_base_branch/1` used to answer this by reading
`plan_context["base_branch"]` and falling back to `"main"`. **Nothing writes
that key** — `PlanContext.build/1` does not produce it, and the `base_branch`
`work.submit` accepts is captured at the protocol level only — so every run
targeted `main`. The first `plan` run to complete end-to-end,
run-776527010ea5d3568b742adbd25ab872, was cut from `feat/mcp-run-details` and
opened PR #420 against `main`: the diff carried an entire unrelated session of
commits instead of the two documents the run produced. An undeterminable base is
now `{:auto_pr_base_branch_unresolved, reason}` and no PR, never a guess —
`{:run_base_branch_unrecorded, run_id}` for absent (no phase started) and
`{:checkout_branch_unresolvable, path, :detached_head | detail}` for malformed
(AGENTS.md 5.3). The `rev-list` gate reads that same base, so it now counts only
the commits the run added on top of its own starting point; against the default
branch it also counted everything the run's base branch already carried, which
is how a run that produced nothing could still look like it had work to propose.

This is the "registered checkout HEAD" tier of
`docs/TRD/TRD-2026-80ba0665-branch-parent-resolution.md`, reached without its
`PlanContext`/`Dispatcher` plumbing: resolving in `PlanContext.build/1` as that
TRD proposes would leave `work.submit` runs — whose `build/1` returns
`:not_applicable`, so they carry no plan context at all — with no base. An
explicit `--base-branch` override is still NOT consumed server-side. (The
`work.*` command ingress described in this passage was retired in favor of
the unified task path — see "Unify Foreman work dispatch onto the task
path" — but the `--base-branch` non-consumption caveat carries over
unchanged to `task.create`. The residual work-request code — the `WorkRequest`
aggregate, the `Work*` events and their projection, `GET /api/work/:id`, the
`foreman_work_get` MCP tool and the executor's `:work_request` source — was
deleted; a persisted `WorkSubmitted` event now falls through
`ProjectionStore`'s unknown-event clause and is ignored.)

**Artifact path is a two-repo contract.** `ArtifactTemplate` expects the phase
artifact at `<artifact_base>/<run_id>/phase-<index>.md` when the phase declares
no `artifact:`. `RunExecutor.foreman_env/3` exports that computed path as
`FOREMAN_ARTIFACT_PATH` on both its non-worktree and worktree clauses
(`run_executor.ex:1647` and `:1653`). The consumer is the `--foreman` path of
the ensemble command YAMLs (`Sunstone/ensemble`,
`packages/development/commands/*.yaml`), which write the phase report to that
exact path in addition to any repo-local report. Absent the variable, ensemble
behavior is unchanged, so the two repos deploy in either order.

**That export was dead from the day it was written until c739e8c9, and this
file claimed it worked the entire time.** `Overwatch.start_phase/2` forwarded
the computed env map to the adapter as `:env_map`, but
`Overwatch.Adapters.JidoHarnessWorker.init/1` read only
`:provider`/`:prompt`/`:driver_opts`/`:result_recipient`, never `:env_map`, and
`run_agent/3` called `Driver.run(provider, prompt, driver_opts)`. Nothing past
Overwatch read the map, so NO variable Foreman exported ever reached a
dispatched agent: `FOREMAN_ARTIFACT_PATH`, `FOREMAN_RUN_ID`, `BEADS_DB`,
`TRD_SCOPE`, `FOREMAN_WORKTREE*`, and every project-configured
`WorkerEnvironment` variable were all unset at the agent. c739e8c9 added the
missing hop: `init/1` folds `:env_map` into `driver_opts` as `env:` (overlay),
and a non-map raises rather than degrading to no env
(`jido_harness_worker.ex:90-105`).

**Project `config.env` was a second dead export on the workflow door, until E0-S3.**
`prepare_agent_launch/5` passed `env_map:` as the `FOREMAN_*` map only, so
`Overwatch.build_launch_env/2` (which reads `WorkerEnvironment.build_env_map/1`
only when `:env_map` is nil) never ran for workflow runs; only the redaction
list used the project env. Now `prepare_agent_launch/5` computes the project env
once and sends `Map.merge(project_env, foreman_env)` (FOREMAN_* wins on
collision, so project config cannot spoof `FOREMAN_RUN_ID`/`FOREMAN_ARTIFACT_PATH`)
and derives `secrets:` from the same snapshot. Reserved-variable policy belongs
to the E4 environment record. Jobsite `agent.env` is a separate, allowlisted
mechanism and is unchanged.

**The recorded artifact path is not durable; the archive copy is.** `{task.projectReportsDir}` puts a phase's report inside the run's worktree and `PhaseCompleted.artifact_path` records that path, which dies with the worktree: on the live install 80 of 103 recorded reports read `state: "missing"` through `GET /api/runs/:id/artifacts`. `ForemanServer.RunArtifacts` now owns a copy at `<artifact_base>/<run_id>/archive/phase-<index>.md` (`archive_path/3`, derived only from the run id, which raises `UnsafeRunId` when it cannot name a directory, and the integer phase index, never from a client string). `archive/5` is the only writer: `RunExecutor.phase_finish/5` calls it after `ArtifactTemplate.describe/1` and before `phase.complete`, and `RunArtifacts.Backfill` calls it once per boot for the reports recorded earlier. `read/3` is the only reader: the recorded file first, and it is served while it still hashes to the recorded digest; the archive is read (`source: "archive"`) only when the recorded file is gone (`:enoent`) or no longer hashes to the recorded digest and the archive copy does (a later run of the task or a commit overwrote the shared report path). A changed recorded file with no matching copy is still served, with `sha_matches: false`. **The sha rule: a copy is kept only when its bytes hash to the digest being recorded.** The writer hashes what it copies in the same pass and renames a temp file into place; a mismatch returns `{:error, {:sha_mismatch, expected, actual}}` and a warning naming both hashes, never a copy. An archive failure is a warning, never a failed phase. The executor writes under `state.artifact_base` and the reader and the backfill under `RunExecutor.artifact_base/0`; `init/1` sets the first from the second, which is why they agree, and a test that needs both points `HOME` at a scratch directory. Runs whose worktree was cleaned before the archive existed stay `missing`.

**The artifact is the agent's own file when the agent wrote one (foreman-7qxyk).** The review phases tell the agent to write `REVIEW_REPORT.md` with the machine-read findings and judgement blocks, and, per the contract above, the `--foreman` ensemble commands write their report to `FOREMAN_ARTIFACT_PATH`. `JobsiteObserver` used to call `ArtifactTemplate.write/4` after every agent step, which replaced that file with the agent's final chat message: the blocks vanished, `ReviewFindings` read `absent`, and every PR evaluated `findings_absent` and `risk_high` although the agent's own commit held a valid block. Now `launch_agent/1` (the agent step's `step_started`, iteration 1) snapshots the artifact path with `ArtifactTemplate.fingerprint/3` (the SHA-256 of a non-empty regular file, else `nil`) once the launch is built and before the agent runs, and the agent step's `ArtifactTemplate.write/5` takes it as `baseline: {:snapshot, fingerprint}`: a non-empty file whose content differs from the snapshot is the agent's and is KEPT; a file identical to it (left by an earlier attempt or phase, or, with no worktree, by an earlier run of the task: that path is shared), an empty file or no file is written from the final message, as before. Content decides, never mtime: a checkout or a resume can touch a stale file. The snapshot and the write must name the same path, and the default `phase-<number>.md` is named by the phase NUMBER, not its index, so a test of the wiring has to run both callbacks (`jobsite_observer_artifact_launch_test.exs`); the snapshot given by hand (`jobsite_observer_artifact_test.exs`) cannot catch a snapshot that is never taken. Limits: an agent that rewrites byte-identical content, or a phase a resume (`resume_from`) re-runs whose agent does not rewrite the report its interrupted attempt left, gets its final message written over the file, which is what every run did before. A `command:` phase with no `artifact:` template after the first is not reached: `artifact_path_for/3` builds `FOREMAN_ARTIFACT_PATH` from the 0-based phase index (`phase-1.md` for both the first and the second phase), the observer keeps `phase-<number>.md`, so the agent writes a different file than the one kept. Every reader of the artifact now sees the agent's whole file instead of its final message: the archive copy, the `phase.complete` digest, `GET /api/runs/:id/artifacts`, the findings record, and `AutoPR.resolve_head_branch/1`, which reads a `FOREMAN_BRANCH=` declaration from it (only a whole line at column 0 outside a code fence counts, so a report that merely mentions the text names nothing: foreman-0a8k0).

**An empty review report fails the phase.** `RunExecutor.phase_finish/5` rejects a report named `REVIEW_*.md` that is missing or whitespace-only with `{:review_artifact_missing, path}` / `{:review_artifact_empty, path}` (surfaced as `:phase_finish_failed`), before the phase PR is requested or `PhaseCompleted` recorded; every other agent phase's declared artifact is checked separately (see "An empty artifact fails any agent phase"). `PrRisk.parse_judgement/1` reports a start marker that is not exactly `FOREMAN_RISK_JUDGEMENT_START` (e.g. `JUDGMENT`) as `malformed` / `invalid_field` with `found ..., expected ...` detail, shown in the rubric's judgement rule; there is no lenient parse. A marker that begins a line at column 0 but is followed by more text (the whole findings or judgement block on one line) is `malformed` / `invalid_field` too (`ReviewFindings.extract_block/3`, the one implementation; the reason is `{:invalid_field, detail}` and the detail says the marker must be alone on its own line); quoted, indented, `> `-prefixed and fenced mentions stay `absent`. Every other AGENT phase's artifact is checked too (below); a `command:` or `bash:` phase may print nothing and is not. The check runs after the commit step, so a failing review phase leaves its empty report committed on the branch.

**A malformed review block fails the phase too (run-3527ff6d).** The empty-report check and this one are a single read: `RunExecutor.phase_finish/5` loads a `REVIEW*.md` report once through the bounded `ReviewFindings.load/1` (4 MiB; non-regular files refused), so an oversized report is never read whole, and fails the phase, still before the phase PR is requested or `PhaseCompleted` recorded, with `{:review_findings_malformed, path, reason}` when `ReviewFindings.parse/1` answers `{:malformed, reason}` (an oversized report is `:too_large`) and with `{:review_risk_judgement_malformed, path, defect}` when `PrRisk.parse_judgement/1` answers `status: "malformed"` (a report that exists but cannot be read, e.g. permission denied or a directory, is `{:review_artifact_unreadable, path, reason}`; only `:enoent` is `{:review_artifact_missing, path}`). A report with no block is NOT an error here: a review that did not run writes none (the CodeRabbit prompt does so when its engine could not run), and `findings_absent` / `risk_missing` stay the evidence downstream. `:legacy_format` is a malformed reason and fails too, so a run's own report never reaches the PR gate in the old shape; the waivable `findings_legacy_format` remains only for reports that already exist. Before this, a marker followed by its JSON on one line completed the phase, opened the PR, and was only reported as `findings_malformed` + `risk_high` by the merge gate. Live-verified in both directions on 2026-12-08 against the merged server: a review whose report held the marker and its JSON on one line failed `repo-rules-review` with `{:review_findings_malformed, path, :unterminated_block}` and opened no PR; a plain review with the shipped prompts wrote own-line markers, completed both phases and opened a PR. The reason is `:unterminated_block`, not `invalid_field`, because the one-line START marker is not counted as a marker while its END marker on the next line is, so the block reads as ended-but-never-started. (A live proof must run on the server's real code directory: `foreman-server` serves the private merged-main worktree `~/Development/worktrees/foreman.serve` and moves it to `origin/main` on `start`/`fg` (it used to pick the shared checkout when that had the operator-token rename, which left a server without the gate); check its working directory and the compiled beam before trusting a live proof.)

**An empty artifact fails any agent phase (foreman-n0td6).** After the review checks, `RunExecutor.phase_finish/5` requires the DECLARED artifact (`artifact:` in the workflow: `PLAN.md`, `FIX_REPORT.md`, `ASSESS_REPORT.md`) of every `:prompt` phase (`PhaseSpec.action`, derived from `command:` / `bash:` / neither) to exist and hold something: `{:phase_artifact_missing, path}` (`:enoent`), `{:phase_artifact_empty, path}` (whitespace only), `{:phase_artifact_unreadable, path, posix}` (anything else, e.g. a directory), before the phase PR and before `PhaseCompleted`. `ArtifactTemplate.write` falls back to the agent's final text when the agent wrote no file, so the artifact is empty only when the agent produced no text at all (a turn that errored, or said nothing); that left an empty `PLAN.md` and the phase completed anyway. A report that says it had nothing to do (the one-line `FIX_REPORT.md` "Blocked: no plan found") is NOT empty and passes: the gate stops the empty plan, not a fix phase that is told to run without one. A phase that declares no artifact is not checked (its path is the default `phase-N.md` holding the agent's final text, which the workflow never asked for), and neither is a `command:` / `bash:` phase. The check runs after the commit step, so a failing phase leaves its empty report committed on the branch, as the review gate does. the `fix` phase then ran on nothing (run-3527ff6d, PR #1019) and the runs of 2026-12-08 repeated it. The read is the bounded `ReviewFindings.load/1` (a report over 4 MiB is plainly not empty and passes); a `REVIEW*` artifact keeps the `review_artifact_*` reasons. The pi-side half (an errored final turn fails the run instead of completing it) is in `run-logs-known-issues.md`.

**A junk plan fails the plan phase (foreman-oilgv).** Presence is not enough: a degenerate pi turn left a `fix` plan phase `completed` with an 83-byte `PLAN.md` holding only `{"path":"...","line_start":100,"line_end":250}`, and the fix phase would have implemented it literally. A size threshold is the wrong check (junk can be long), so inside `assert_declared_artifact_present` (same single bounded `ReviewFindings.load/1` read, before the phase PR and `PhaseCompleted`) `ForemanServer.Workflow.ArtifactStructure` requires EVERY section `fix-plan.md` mandates (Verdict, Root cause, Failing check first, Edits, Verification, Out of scope), or fails the phase with `{:phase_artifact_malformed, path, {:missing_sections, [names]}}`. **The gate applies to the plan only.** It is keyed on the phase's `prompt:` file name (`fix-plan.md`), not the artifact name, so a custom workflow that names its artifact `PLAN.md` but uses its own prompt gets the presence check only; `FIX_REPORT.md`, `ASSESS_REPORT.md` and the discover/implement/verify/release reports keep the presence check only. The fix report is deliberately not gated: measured over the committed real reports, a strict `fix.md` gate would have failed 15 of 21 `FIX_REPORT.md` files (about 10 are final-turn chatter from runs whose code and PR were fine, 5 are real reports in other shapes), and the report does not feed the PR body, whereas the fix phase implements the plan literally. The module stays generic (`ArtifactStructure.requirements/0` can grow). The tolerance is in the matching, not the count: a section is a markdown heading or a bold label, compared case-insensitively ignoring numbering, punctuation, singular/plural and the articles a/an/the, and a section whose body is `Unknown` counts as present; a 3-of-6 plan fails (truncation is the degenerate shape). The prompt-sanctioned single-line `Blocked: no issue description supplied` plan passes (tolerant of blockquote, heading and list markers, emphasis and case; a multi-line plan opening with `Blocked:` fails). `artifact_structure_test.exs` parses `fix-plan.md`'s `## Output` numbered list and asserts it equals the validator's list, so editing the prompt without `ArtifactStructure` fails the build.

**There is no `default_branch` project setting.** It was stored on
`Aggregates.Project` and projected (defaulting to a fabricated `"main"`) but
nothing read it; the base branch is the registered checkout's current branch, latched per
run (above). It is removed: `project.register`/`project.update` carrying it fail
with `{:setting_removed, :default_branch}`, and historical `ProjectRegistered`/
`ProjectUpdated` events that still carry the key replay unchanged because the
aggregate and projection handlers read keys with `get/2` and never decode these
events through `EventCodec` (which would reject unknown keys).

**`JidoHarnessWorker.init/1` is the single hop every phase env var depends on.**
When a variable "is exported but has no effect", read that function FIRST. An
export in `foreman_env/3` proves only that Foreman computed the value; it is not
evidence that any agent received it.

**Every pi phase worker Foreman launches carries `PI_SUBAGENT_CHILD=1`.** Injected
in `RunExecutor.build_agent_launch/10`, the same function that builds
`foreman_env/4` (and so `FOREMAN_MODEL`), which is why it hangs off the launch
env and not `foreman_env/4`: the marker must be present
wherever Foreman resolved a model, even if pipeline dispatch moves. pi itself
does not read the variable (no reference in pi-coding-agent 1.6.0); it is the
convention `pi-subagents` uses to mark the child sessions it starts, and
machine-wide pi extensions honour it, each only as far as it chooses. Verified
against the extensions installed on the operator's host: `pi-advisor-flow` 0.9.1
skips its `setExecutorModel`/`setThinkingLevel` override and model-select sync;
`pi-subagents` 0.89.0 registers nothing (`index.js`), so a phase agent has no
`subagent` tool; `pi-goal-x` registers no goal tools or commands
(`goal-session-safety.ts`). Without the marker, an extension installed on the
host silently replaces the project `thread_model` mid-phase. Delivery, observed
with a stand-in `pi` executable that dumped `env -0`: the launch's `env_map`
reaches the process through `Overwatch.start_phase/2`, `JidoHarnessWorker.init/1`
(driver `:env`) and the harness pi adapter, overlaid on the ambient
environment; a claude phase got no marker.
Scope limit, verified against `~/.pi/agent/npm/node_modules/pi-advisor-flow/dist/index.js`
(0.9.1): `isMarkedSubagent()` gates only the model/effort override (model refs at
`:288`, `:290`, `:295`, `:4799`, `:4845`, `:4855`, `:4887`), so the advisor gates
(`advisorPlanGate` `:51`, `advisorCompletionGate` `:53`, `advisorBlockOnBlocked`
`:57`) still apply to Foreman phases — they follow the extension's own config,
not this marker. Do not document the marker as "advisor extensions stand down
entirely". Operator-facing note: `docs/user-guide.md` §7.3.

**Jido Harness provider/model selection is explicit.**
`ForemanServer.AgentRuntime.JidoHarness` is the source of truth for supported
providers (`@supported_providers == [:pi, :claude]`) and normalizes string
provider keys from workflow context. A LiteLLM proxy is NOT a harness
provider — it is a model dispatcher reached *through* the `:pi` provider (or
`:claude`) by pointing the harness at a proxy-served model name; there is no
`:litellm` atom. `RunExecutor` maps phase `models.default` to
`context.model` / `FOREMAN_MODEL`, and `JidoHarnessAdapter` forwards that model
to the selected provider. Never infer provider from model name.

The corrected consequence: no dispatched run had ever recorded an artifact, and
the cause was this dropped env map — not agents ignoring the contract. The
previous version of this passage instead blamed an inferred agent convention
(`docs/reports/<project>-<task-id>/IMPLEMENT_REPORT.md`) for the missing
artifacts. That was wrong, and because the claim lived here it was re-derived as
established fact and drove repeated misdiagnosis of agent behavior across a
whole session. The decisive evidence is the agent's own probe from inside the
dispatched process: run-d6cdefe69706087e6bce5b1a10b95384's pi transcript runs
`test -n "$FOREMAN_PRD_PATH" && … || echo 'FOREMAN_PRD_PATH unset/empty'` at msg
#45 and gets `unset/empty` back at msg #47.

**A `command:` phase has no in-prompt channel at all.** `prepare_agent_launch/5`
(formerly `dispatch_agent/5`) substitutes the rendered command string for the rendered prompt
(`prepare_agent_launch/5`); `request.prompt` survives only as the fallback for
a command that renders to nil, so for any real command phase it is discarded.
Built-in `prd`/`fix` command phases keep those command prompt bytes unchanged;
Foreman-owned inbox progress guidance rides separately through worker
`system_prompt`.
Anything such a phase must know — the artifact path, and the task subject
itself — therefore travels by env or does not travel. With neither, the agent
reconstructs a subject from repository reconnaissance: three live runs
dispatched with three different descriptions all produced a PRD about the same
unrelated "curated ensemble workflows" topic, because that is what greps of this
repo return. This is why `assert_plan_subject/3` refuses to dispatch any
discovery-gated phase whose env carries no `FOREMAN_TASK_TITLE`.

**Planning documents are DISCOVERED, not mandated.** Foreman does not tell a
plan agent what to name its PRD or TRD and does not gate on a name it computed.
`RunExecutor.enforce_required_file/4` routes `requiredFile: planning.prd_path` /
`planning.trd_path` to `PlanContext.discover_document/3`, which takes the
documents NEW IN THE PHASE as the union of two scans in the phase's working
directory, deduplicated:

1. `git diff --name-only -z --diff-filter=A --find-renames <base_ref> HEAD --
   docs/PRD` — what the agent COMMITTED. `--find-renames` is explicit so an
   operator's `diff.renames=false` cannot turn a committed rename into an
   apparent addition.
2. `git status --porcelain -z --untracked-files=all -- docs/PRD` — what the
   agent left untracked or added in the working tree.

`base_ref` is the commit the phase's checkout stood at when the phase started.
On the run's FIRST phase that is where `Worktree.create/1` pinned the worktree,
carried back on the record by `create_run_worktree/2`; on every later phase it is
the shared checkout's current `HEAD`, refreshed by `reuse_run_worktree/2` (it
used to come from the deleted `create_phase_worktree/4` /
`create_default_worktree/3` pair, one worktree per phase). Either way
`capture_planning_document/4` reads it from run state with no new event.
The invariant that makes this deterministic is one the pipeline
already enforces — the tree is clean when a phase starts, a dirty worktree
HALTs — so it is not a heuristic: no newest-mtime, no name matching. Renames
and edits of documents that already existed at `base_ref` are not candidates;
the gate proves a NEW document exists. Each outcome is its own error (AGENTS.md
5.3): one candidate captures, `:planning_document_absent` means the agent
produced nothing, `:planning_document_ambiguous` names every candidate rather
than picking one, `:planning_document_scan_failed` means git could not read the
directory or the base at all, and `:planning_document_base_unknown` means
Foreman has no base for the phase (a phase configured with
`worktree: enabled: false`) — never a silent fall back to the working-tree scan.

The committed half is not an edge case: it is what the ensemble skills do. The
working-tree-only gate failed run-9ff0f0ffc7e5845265d0cdcf8eb0ac2d with
`{:planning_document_absent, "docs/PRD", …}` 30 seconds after polling had seen
`?? docs/PRD/PRD-2026-96266fc0-durable-run-log-store.md` — the agent had
committed it, so the scan saw a clean tree and reported "produced nothing".

`PlanContext.capture_document/3` writes the captured relative path into the
run's plan context under the same key, so `create-trd` reads the PRD the
`create-prd` agent actually wrote. `RunExecutor` joins it onto the phase cwd in
one place, `resolve_phase_path/3` — do not reintroduce a second computation;
rooting planning paths at the project root at build time was half of an earlier
failure, because the agent's cwd is the worktree. Capturing the PRD also
re-keys `planning.correlation_id` off the captured filename: PRD<->TRD pairing
rides on that id, and the run-derived one belongs to a document that was never
written. A filename carrying no id drops the key rather than keeping a
plausible-looking wrong answer.

Why the mandate was abandoned: `foreman_env/3` used to export
`FOREMAN_PRD_PATH`/`FOREMAN_TRD_PATH` and the gate required that exact file.
It failed in three consecutive live runs
(run-d6cdefe69706087e6bce5b1a10b95384, run-dda353905d237cfd2557a706dd930bdd,
run-3da49f9ed1ae01f932092b31335b5623), each with a different task description
and each producing a PRD about the same unrelated subject. Two independent
causes, and neither was "the agent disobeyed":

1. **The variable was never delivered.** The dropped `:env_map` documented
   above: until c739e8c9 no `FOREMAN_*` export reached any agent, so the gate
   required a path the agent could not read.
2. **The subject was never delivered either.** With no title or description in
   env and none in the prompt (a `command:` phase's prompt is literally the
   command string, see above), the agent reconstructed a topic from repository
   reconnaissance — the same transcript greps the repo for
   `curated|ensemble|workflow dispatch` by msg #8. The filename gate was
   catching that by accident. Discovery would not, so `foreman_env/3` now
   exports `FOREMAN_TASK_TITLE`/`FOREMAN_TASK_DESCRIPTION` and
   `assert_plan_subject/3` refuses to dispatch any discovery-gated phase whose
   env carries no `FOREMAN_TASK_TITLE`, failing `{:plan_subject_missing, …}`
   before a worker starts. Accepting whatever an uninformed agent wrote is the
   plausible-looking success this file exists to forbid.

`FOREMAN_SOURCE_PRD_PATH` carries the captured PRD forward as an INPUT: absent
on the phase that produces it, present for every phase after, so `create-trd`
consumes a named document instead of globbing `docs/PRD`. It is deliberately
not the old name — `FOREMAN_PRD_PATH` meant "write here", it is deleted, and
recycling the name for "read here" would leave two contradictory meanings in
circulation. Its consumer is `create-trd.yaml` (the former
`create-trd-foreman.yaml` was removed), which STOPs when it is set and missing rather than falling back.

**A run has exactly ONE worktree, the whole workflow executes in it, and the
`worktree:` block is declared at the WORKFLOW level.** The block sits at the top
of the manifest beside `name:` and `phases:`, never on a phase — a run has one
worktree, so a phase has nothing to decide about it. `WorktreeSpec.normalize/1`
is the only normalizer; `RunExecutor.extract_worktree_spec/1` reads the block off
the frozen `workflow_snapshot` into `state.worktree_spec`.

Fields, all optional: `enabled` (default true; `false` opts the whole workflow
out), `base`, `branch` (default `foreman/{task_id}/{run_id}`), `path` (leaf directory,
default `workspace`), `cleanup` (default `never`). `{task_id}` and `{run_id}`
are template placeholders. `{phase}` was dropped with the move: it named a
per-phase branch and directory that no longer exist.

`create_run_worktree/2` is the single provisioning path. Absent a `worktree:`
block it provisions one directory
(`~/.foreman/worktrees/<project_id>/<task_id>/<run_id>/workspace`) on one branch
(`foreman/<task-id>/<run-id>`) — both DEFAULTS, overridable by the workflow's `path:` and
`branch:` — and every later phase reuses that record via
`ensure_run_worktree/2` -> `reuse_run_worktree/2`, reading its predecessors'
output as ordinary files. `remember_run_worktree/2` latches the record on key
presence, so the first phase provisions and the rest reuse.

Whether the base is pinned is a property of the RUN, not of the declaration.
`resolve_run_base/3` detects an ImplementationContext by the presence of the
values it freezes: with one, `project_root`/`source_revision` come from plan
context, a declared `base` must resolve to that same revision
(`assert_base_matches/3`, TRD Decisions 3/5), and
`implementation_key`/`trd_scope` ride on the record; without one, the root is the
project's registered path and the base is the recorded base branch's fetched
`origin` tip (its LOCAL tip when `origin` gives none; never the checkout's
`HEAD`). A
partially-populated plan context is a hard error, never a silent fall back to
`HEAD`.

A reused worktree carries exactly one per-phase value: `base_ref`, refreshed to
the shared checkout's current `HEAD`. That is what keeps the discovery gate
scoped per phase — `capture_planning_document/4` diffs `<base_ref>..HEAD` for
documents NEW IN THE PHASE, and `commit_phase_worktree/4` commits at each phase
boundary, so `HEAD` at phase N's start is exactly what phases 1..N-1 produced.
Phase 1's PRD therefore correctly does not read as new in phase 2. A worktree
that has vanished mid-run is `{:run_worktree_vanished, path}` and an
unresolvable `HEAD` is `{:run_worktree_head_unresolvable, path, reason}` — never
a silent re-provision, which would run the phase against the wrong tree.

This replaced a per-phase design on both axes, and the second axis is the
subtler one. Each phase used to create its own worktree and branch, cut from the
predecessor's branch tip by `phase_lineage_base_ref/2`, destroyed at the phase
boundary by `cleanup_phase_worktree/4`; both functions are **deleted**. And each
phase used to carry its own `worktree:` block, which for a run-scoped resource
meant N declarations could contradict each other while only the first could
possibly be honored.

Worse, the phase-level block selected between two non-interchangeable
provisioning functions — declaring it routed the run through
`create_phase_worktree/4`, which required an ImplementationContext. So
`worktree: {enabled: true}` on `prd.yaml` or `fix.yaml` did not restate the
default; it changed the code path and failed provisioning on the first phase.
An earlier version of this section documented that as a rule to work around
("only `implement-trd*.yaml` may declare the block") instead of a defect to fix.
Documenting a trap is not the same as removing it: there is now one provisioning
path and the block is legal on every workflow. Do not reintroduce
`phase_lineage_base_ref/2`, `cleanup_phase_worktree/4`, `create_phase_worktree/4`,
`create_default_worktree/3`, or a phase-level `worktree:` key.

Three normalizers for this one block existed at once: `PhaseSpec`,
`Catalog.normalize_worktree/1`, and the executor's own reads — and the catalog's
injected defaults DISAGREED with the executor's (`branch:
"foreman/{run_id}/{phase}"`, `cleanup: "always"`). `Catalog` now carries the
block verbatim and injects nothing, precisely so "declared nothing" stays
distinguishable from "declared the default"; that difference is load-bearing for
`enabled`. Normalize once, at the executor boundary (AGENTS.md §5.4).

The `Interpreter` validates the block once at workflow level, so its error
messages no longer carry a phase index. Supporting a top-level `worktree:` also
required teaching `parse_root_entries/3` that a top-level key with no inline
value introduces a nested mapping — only `phases:` had been allowed to nest, so
`worktree:` parsed as the empty string and left its own indented lines
unconsumed. That surfaced as `no case clause matching` with the whole token list
inspected into the message, because `parse_root!/2`'s leftover clause matched
only a SINGLE unparsed line; it now matches with a tail and names the offending
line.

**Worktree cleanup is run-level, declared as `cleanup: always | never |
on_success`, default `never`.** `never` never reclaims here; `always` reclaims on
success and on failure; `on_success` reclaims only on success, so a failed run's
checkout survives for forensics. `cleanup_run_worktree/2` takes the outcome —
`finalize_run/1` passes `:success` after AutoPR (the worktree is the checkout
AutoPR pushes from, so anything earlier deletes the work before it can be
proposed) and `finalize_terminal_and_stop/2` passes `:failure`. `RunDeleted` still
fans out to `Worktree.clean_for_run/1` for runs that end another way.
`worktree_cleanup/1` returns `{:error, {:worktree_cleanup_invalid, other}}` for
any other value rather than defaulting, so a misspelled `cleanup: allways` cannot
read as a working declaration.

`on_success` is the sharpest instance of this file's core failure mode. The
`Interpreter` validated it as legal from the day the block was introduced, and
`ManifestWriter` round-tripped it with test coverage, while `worktree_cleanup/1`
matched `"never"` and sent everything else — `on_success` included — to
`:always`. A manifest asking to KEEP the checkout on failure had it deleted, on
exactly the path where the evidence mattered. Nothing failed, because the schema
and the writer agreed with each other and only the consumer disagreed. When a
validator accepts an enum value, grep for a reader of every variant before
trusting that the value does anything.

An in-flight attempt at the cleanup fix introduced a second key,
`clean_worktree`, and stopped reading `:cleanup` entirely. It silently orphaned
the `cleanup: never` already declared by both `implement-trd*.yaml`, and escaped
notice only because the new default happened to agree with the orphaned
declaration. `clean_worktree` is NOT and never was a manifest key — it is the
`VcsAdapter` operation name for removing a worktree
(`VcsAdapter.Default.clean_worktree/2`). It was also added to
`PhaseSpec.@worktree_fields`, where it normalized a key no module read. Both are
removed.

**Foreman owns the commit.** `commit_phase_worktree/4` stages and commits
whatever the phase produced, so an agent that writes files without committing
still leaves the run a proposable branch. Emptiness is decided by
`git status --porcelain --untracked-files=all`, never by `git commit`'s exit
code: after `git add -A` a clean tree and a genuine failure both exit 1, and git
prints "nothing to commit" to stdout rather than staying silent, so the first
implementation's "exit 1 with empty output means clean" test matched the failure
case and reported real errors as a clean tree. A clean tree is
`{:ok, :nothing_to_commit}` and creates no commit, preserving the invariant that
AutoPR proposes only real work. Every git failure is `{:error, …}`; the first
implementation returned `{:ok, :skipped_no_worktree}` for a failed `git add`, a
missing `project_root`, a non-zero `git commit`, and an unrecognized exit code
alike, so a phase whose work was never committed completed as a success (AGENTS.md
5.2). The commit uses `-c user.name` / `-c user.email` overrides so it cannot
fail on a checkout with no identity configured, and `--no-verify` so a repository
pre-commit hook cannot fail the phase or rewrite the agent's output.

Keep three tiers of proof distinct here, because collapsing them in either
direction is how this section's worst errors were made. **Proven by code:** the
base selection above. **Proven by test against real git, no filesystem or git
mocks:** every phase runs in one checkout, and each phase's discovery gate
scopes to its own document. `run_executor_test.exs` drives the real
`RunExecutor` through a two-phase default-worktree run: phase 1's scripted agent
writes a PRD and does NOT commit it, phase 2's agent calls `File.regular?` on it
from the shared worktree and the test asserts it true, asserts both phases were
handed the same `FOREMAN_WORKTREE_PATH` and the same
`FOREMAN_EXPECTED_BRANCH`, asserts phase 2's `FOREMAN_SOURCE_REVISION` advanced
to the commit Foreman made on phase 1's behalf while refuting it is the run
base, and asserts the worktree survives run completion with the run branch
carrying the PRD.
`run_executor_run_worktree_test.exs` pins the subtlest part, which is exactly
where a silent regression would hide: against the refreshed base,
`discover_document(wt, "docs/TRD", phase2.base_ref)` returns the TRD while
`discover_document(wt, "docs/PRD", phase2.base_ref)` returns
`{:planning_document_absent, …}` — the inherited PRD correctly does NOT read as
new in phase 2 — yet against the RUN's base the same PRD call returns
`{:ok, prd}`. That contrast is the proof that `base_ref` must advance with the
shared checkout or the gate mis-reports. The same file pins the commit path
against real git: a checkout with `user.email`/`user.name` unset still commits,
an untracked-only file counts as work, a clean tree creates no commit, and a
directory git cannot read is an `{:error, …}` rather than a skip.
**Not proven:** a live end-to-end plan run. No dispatch has executed since the
fix.

Do not collapse those tiers. Reading "proven by code" as "works in production"
is the `FOREMAN_ARTIFACT_PATH` error one paragraph above — computation proven,
delivery assumed. Reading "proven by test against real git" as "unproven" is the
same loss of information in the opposite direction. The STOP-on-missing rule
above is what keeps a failure here loud, naming the absent path instead of
producing a silently mis-sourced TRD.

**A run's outcome can be checked after its LAST phase's commit (`implement-trd-beads`, PR 2 of TRD-2026-72f477ca).**
`JobsiteObserver` calls `RunExecutor.verify_run_outcome/2` on the `:commit`
step of the final phase only (before the stack-PR record and `phase.complete`);
an `{:error, %FailureCause{}}` becomes `{:outcome_failed, reason}` and the phase,
run and task fail through the normal failure path, so the usual failure
side-effects (e.g. the Beads `blocked` transition comment) apply. The only check
today is `Workflow.BeadsTreeCompletion`, and it applies only when the frozen
plan context carries a `bead_id`. It exists because a `/skill:` phase is a
prompt with no exit code: an agent that stops short (`EXECUTION BLOCKED`, a
refused quality gate, a failed `br` call) simply ends its turn and the phase
completes. See `beads-runtime-and-dispatch.md` for the graph rules.

`cleanup_phase_worktree/4` is **deleted** — worktree reclamation is now
run-level (`cleanup_run_worktree/2` from `finalize_run/1`). The paragraphs
below described its behavior and are kept because the reasoning error they
record is the transferable part.

An earlier version claimed `cleanup_phase_worktree/4` "force-deletes its
branch". **That was wrong when it was written, not merely stale.** It reclaimed
disk only, via `Worktree.clean/1` -> `VcsAdapter.Default.clean_worktree/2`,
whose entire git surface is `git worktree remove` (`default.ex:193`) followed by
`git worktree prune` (`:199`) — no ref is written or deleted anywhere in it.
`delete_branch/1` is private to `worktree.ex` (`:269`, `:281`) and its
only caller is `Worktree.clean_for_run/1` (`:228`), which `Dispatcher` invokes
solely on `RunDeleted` (`dispatcher.ex:163`) — after the run is already
terminated. That is still true of `clean_worktree/2` today, and it is why
run-level cleanup reclaims the directory without touching the run branch AutoPR
has already pushed.

Empirically, too: phase 1's branch from the failed
run-d75304aca144c15409087ed744e2a7dc is still at `b9c93aa7` and still carries
`docs/PRD/PRD-2026-6a25501b-durable-run-log-store.md` long after that run's
cleanup ran.

How that error was made is worth more than the correction: the claim came from
the function's NAME and its presence in the cleanup path, never from its call
graph. It then travelled into a design question posed to the user as though it
were established. Before asserting that a function does something destructive,
read its callers — same class as concluding from a stale binary's surface
instead of the source (see Documentation Discipline).

When changing that contract, change both sides. A Foreman-side export with no
consumer is dead plumbing — an earlier attempt at exactly this was reverted for
that reason. Note also that only a command YAML's `mission.summary` is emitted
by *every* ensemble generator: `constraints` and `parameters[].description` are
dropped by the codex generator, so a rule authored only there is invisible to a
codex-backed agent.

Prompt rendering itself is NOT the problem, despite what
`docs/reports/foreman-foreman-dispatch-fix-verify-rdrq/IMPLEMENT_REPORT.md`
claims. `prompt_renderer_test.exs` renders the bundled `implement.md` with
`artifact_path` in the assigns and passes. That report's agent was on a
`command:` phase, so it never received a Foreman prompt at all; it read the
checked-in template at `priv/defaults/workflows/prompts/implement.md`, which
legitimately contains an unrendered `{{artifact_path}}` because it is the
source template. Do not re-chase it as a rendering defect.

**The merge gate is reachable by an operator only — never add an agent path (2026-10).**
`run.pr.ready` had a complete aggregate handler and no producer, and `merge_approve` /
`run.pr.merge` were in neither operator allowlist, so no run could ever merge. Now:
`RunExecutor.signal_pr_ready/2` dispatches `run.pr.ready` after AutoPR creates the final PR
(a run whose PRs are all `stack_pr` phase PRs does reach the gate: `maybe_auto_pr/1` returns
the phase PR as the run's PR, so `finalize_run/1` associates it and signals `run.pr.ready`;
it is `:noop` only when no phase PR URL is recorded); `merge_approve` and `run.pr.merge` are operator commands on
`POST /api/commands` and `foreman run approve-merge|merge`. The real GitHub merge runs in
`ForemanServer.RunPrMerge`, called from `CommandGateway.dispatch_operator/2` BEFORE the
command is dispatched and never inside the aggregate — the actor re-runs `handle_command/2`
on a version conflict, which would repeat a real merge. `RunPrMerge` reads the gate from the
event-sourced aggregate (not the ETS `MergeGate`), pins `gh pr merge --squash
--match-head-commit` to the head SHA the operator approved (`MergeGateApproved.head_sha`, held in the
aggregate's `merge_pins`; the head stored in `PrReady` is only the fallback when no pin is recorded),
skips `gh` for a PR that is already merged at that same head (merged at any other head is
`head_moved_since_approval`), and REPLACES the caller's payload wholesale. `approver_identity` is a
client-supplied string checked against `ApproverAuthorizer`'s hardcoded
`["github:ldangelo"]`; the API bearer token is the real trust boundary. So do NOT add an MCP
tool for either command: an agent with write MCP could approve and merge its own PR
(`MergeToolRefuser` exists for the same reason).

**An approval names the head it is for, and a push voids it (foreman-ehxy6).** `merge_approve`
requires `head_sha`. `CommandGateway` reads the live PR head (`GitHub.PrStatus.fetch`, i.e.
`gh pr view`) before dispatching, never inside the aggregate, and refuses a different head
(`{:head_sha_mismatch, supplied, live}`) or none (`{:missing_or_invalid, :head_sha}`). GitHub is
the authority, not the recorded `pr_watch` head: that lags a push, and polling is opt-in. The
approval pins exactly that commit. Before this, the pin was inferred from the event stream (the
head the PR watch had last recorded), so an approval could pin a head the operator never saw,
and a push after approval stranded the PR: `merge_approve` was refused
(`merge_gate_already_approved`) while `run.pr.merge` was refused (`head_moved_since_approval`).
Now a head that differs from the pin of an approved gate returns the gate to `:pending` with
the pin cleared: `run.pr.rehold` (system-only; emits `MergeGatePending` with `reason`,
`approved_head_sha`, `head_sha`). It is dispatched from two places: `CommandGateway.dispatch_system/2`
after every `run.pr.update|checks|review` observation, including a deduplicated one (a head that
returns to an earlier recorded head appends no `PrUpdated`, yet it must still be compared), and
the `run.pr.merge` side effect when `RunPrMerge` answers `head_moved_since_approval` (a push
nothing observed, e.g. polling off). The moved head is never adopted as the pin: re-pinning
would carry an approval over to code the operator never reviewed. A fresh operator
`merge_approve` naming the new head is required, and the old approval is not honoured again,
even if the head later returns to it. The decision is made in the aggregate from its own state,
so it is idempotent; the command id carries the approval's `approved_at` so each approval cycle
can be voided exactly once (a head-derived id would repeat across cycles and the router would
hand back the first cycle's event). An approval recorded before heads were pinned (no
`head_sha` on its event) is pinned at fold time to the head the PR watch had recorded then.

`PrMonitor` (opt-in, `FOREMAN_PR_MONITOR_ENABLED=true`) and `POST /webhooks/github` both
build `run.pr.update` through the one `ForemanServer.PrUpdate` builder, so the same
observation dedupes by `command_id`. A poll, and a webhook delivery that only names the PR
(`check_run`, `check_suite`, review, review comment, review thread, PR `issue_comment`,
`pull_request` `synchronize` / `ready_for_review` / `converted_to_draft`), end in one
observation (`PrWatcher.Observer`) that appends only what changed: `PrUpdated` for a status,
head or base change, `PrChecksChanged` / `PrReviewChanged` when a content digest differs.
Only a `pull_request` delivery that carries the state (`closed`, `reopened`, or any other
action on a conflicted PR) appends `PrUpdated` itself. `PrUpdated` and `PrMerged` are folded
into the PR state and the watch record (`Overview.PrFold`, `PrWatchFold`), not into task
status. The webhook fails closed on `X-Hub-Signature-256` (`503` with no
`FOREMAN_GITHUB_WEBHOOK_SECRET`, `401` for a missing/malformed/wrong signature) and
attributes events by PR URL, never by a payload field. `/webhooks/external_trigger` and
`/webhooks/operator/ingest` still have no authentication.

**The workflow door persists the provider session id (2026-10).** `WorkerStarted.session_id`
is a Foreman-generated handle (`"session-" <> uuid`, `jobsite/runners/overwatch.ex` `generate_session_id/0`),
NOT the provider's. The real id is `Jido.Harness.RunResult.provider_session_id`, and it used
to die inside `JidoHarnessWorker.normalize_result/1`, which keeps only the text. The worker
now builds a `ForemanServer.Overwatch.RunMeta` from the `RunResult` BEFORE normalising (so a
failed run still yields its id — it is the one a fix thread resumes) and sends it as the 4th
element of `{:agent_done, result, log_events, meta}`. It then emits `WorkerSessionBound`
(typed event, decoded by `Aggregates.Worker`) strictly BEFORE `WorkerExited`, and only when
the id is a non-empty binary. `ProjectionStore` folds it onto the run as `provider_session_id`
(latest) and `provider_sessions` (ordered, idempotent per `{worker, provider, model, id}`),
and `Review.Capture.close_run/2` copies the de-duplicated ids into the archive manifest.
Historical runs project `nil` / `[]`. The worker result message shape
`{:worker_result, {:ok, text} | {:error, code}}` is unchanged.

**The session record also carries the phase's `approval_mode` (2026-10, live finding).** A session id
alone is not enough to continue an agent: `PrFix` resumed a claude session with the right provider,
model and id, but the fix jobsite's agent had no `approval_mode`, so the resumed headless claude ran
in its default, interactive permission mode and was refused its first `Edit` and `Bash` call
(`Claude requested permissions to write to ..., but you haven't granted it yet`): the fix ended
`PrFixFinished no_change` ten seconds after it started. Earlier live fix threads had used pi (no
permission prompts at all) or a host whose own claude settings allowed everything, which hid it. The
worker now records the effective mode of its driver options (`RunExecutor.maybe_put_approval_mode/3`:
the phase's `approval_mode:` or an approved tool call's override) on `WorkerSessionBound.approval_mode`
(omitted when none was set), `ProjectionStore` keeps it on the `provider_sessions` entry, and
`PrFix.agent/2` passes it to the fix agent. `prompt` is not passed: a jobsite has no per-call
approval endpoint, and `--permission-mode default` would override what the host's settings allow.
An event written with the field is rejected by an older server's strict `EventCodec` (unknown keys
raise), so that server would not bind the session.

## Silent empty branch and retained worktrees (foreman-koas6, foreman-gr27)

- **Silent empty branch.** foreman-2onq1 (PR #677) fixed the prompt that gave workers the
  checkout's absolute path; a model can still write there. `Workflow.CheckoutGuard` is the
  backstop. It applies only to a run whose workflow declares `commit: true` on at least one
  phase (`CheckoutGuard.expected?/1`): an absent `commit:` is the default, not an expectation
  (`assess` declares none and writes its report outside the worktree, so an empty branch is its
  normal outcome). Bundled: `fix`, `implement-trd`, `implement-trd-beads`, `prd`, `review` are
  guarded; `assess` is not. `RunExecutor.phase_begin/3` snapshots the checkout's `git status`
  entries (path -> status, size, mtime) when the run's worktree is first provisioned, and
  `verify_run_outcome/2` (after the last phase's commit) fails the run with
  `:checkout_written_instead_of_worktree` when the branch has no commit past its base, the
  worktree is clean, and the checkout gained/changed entries versus the snapshot. `.beads/`,
  `.foreman/.gitignore` (`ForemanDir.ensure_ignored/2`) and `.foreman/sessions/` (the per-run
  archive) are excluded as Foreman's own writes (foreman-6u1s0); the rest of `.foreman/` is
  tracked project config, so a worker writing there is still caught. It cannot see: workflows with no `commit: true` phase, runs that committed anything
  (never failed, whatever the operator does), writes leaving status unchanged (ignored paths,
  identical rewrites), secondary repositories of a multi-repo run, resumed executors (no
  snapshot; `nil` passes). Remaining false positive: a committing workflow whose agent
  legitimately changed nothing (e.g. a review with no findings) while the operator edited the
  checkout in the same window; the reason names the files.
- **Retained worktree.** `clean_worktree` is deliberately unforced, so a dirty worktree
  survives. `cleanup_run_worktree/3` now dispatches `run.worktree_retained`
  (`RunWorktreeRetained{run_id, repo_id, path, reason, at}`), folded into the run projection's
  `retained_worktrees`, and logs a warning with the path. It does not fail the run: cleanup
  runs after the work was proposed.

## Failed dispatch left its idempotency key `completed` (foreman-vmmxk)

`HeartbeatLease.release/1` unconditionally called `KeyStore.mark_completed/1`, and
`Runners.Overwatch.dispatch_with_lease/1` released from an `after` block, so a dispatch that
returned `{:error, _}` was recorded as `completed`. Fix: new key status `:failed` (observed
error; may have left side effects; the run's failure path owns it) with `KeyStore.mark_failed/2`;
`release/1` is now cleanup only; `dispatch_with_lease/1` records the outcome inside the `try`
body (an `after` block cannot see the body's bindings), `{:ok, _}` -> `completed`,
`{:error, _}` -> `failed` (except `:worker_timeout` / `:worker_died_no_result`, where no result was observed: those are `ambiguous`, the status crash recovery inspects), before releasing. A raise/throw/exit out of dispatch also marks the key `failed` and is re-raised with its
original stacktrace (release cancels the expiry timer, so leaving it `started` would be
permanent; only a hard kill of the runner process leaves the lease timer to fire -> `ambiguous`. A server restart kills the timer too; the boot scan now handles the leftover `started` key, see below). A success intentionally overwrites an `ambiguous` left by lease expiry (outcome now
known). `CrashRecovery.reconcile/2` returns `{:retry, :previously_failed}` for `:failed`
without a side-effect check or status change; `BootReconciliation` reconciles `:ambiguous` keys, after first turning orphaned `:started` keys into `:ambiguous` (reason `orphaned_started_key`; foreman-dyppr). A key is an orphan only when `RunExecutorLiveness.lookup/2` has no entry for its metadata `run_id` (that table is in-memory and empty after a restart); a key whose run has a live executor is left alone, because the scan is re-armed by `schedule_ambiguous_scan` and can fire after a new run took a lease. Keys with no `run_id` are logged and left. For this to be race-free `dispatch_with_lease/1` records liveness BEFORE `HeartbeatLease.acquire` marks the key `started`. Lesson: a never-resolved intermediate status needs a boot-time owner check, and that check must test liveness, not just status. A release/cleanup hook must never encode an outcome it cannot observe.

## Phase 1 trustworthy PR delivery: how the gate works and how it fails (2026-11)

The durable maintainer reference for `required_checks`. Read with `docs/decisions/phase-1-trustworthy-pr-delivery-exit.md` (what was and was not shown, and the gaps G-01 to G-28) and the operator view in `docs/user-guide.md` ("PR watching and auto-fix"). Every statement below was checked against the source at the PR 9 branch; none was observed in a deployment (the exit record states that no rollout step was taken anywhere).

**The gate is a project setting and nothing else turns it on.** `required_checks` unset (`nil`) is the gate OFF: `merge_approve` reads no evidence, no observation is forced at approval and no report is published, but the approval is refused `:gate_off_not_acknowledged` unless the operator passes `--acknowledge-gate-off` (payload `acknowledge_gate_off: true`, recorded as `MergeGateApproved.gate_off_acknowledged`; AC-001-3); the other refusal such a project can meet is `{:policy_unavailable, _}`, for a run or project the read model does not know. `[]` is the gate ON with no checks (every approval then needs a waiver for `no_checks_configured`). A non-empty list names the checks (`name`, `kind` `check_run|status_context`, optional `workflow` and `allow_skipped`, at most 20 entries). The setting is operator-only (`foreman project update --required-checks`); MCP and the coordinator are refused (`operator_only_setting`, `forbidden_setting`). A waiver and the evaluator are bound to the policy VERSION (first 16 hex of the SHA-256 of the sorted, normalised entries): changing the list voids every waiver, so waiving check A and adding check B later refuses the approval for A and B.

**What the gateway stamps at `merge_approve`** (`CommandGateway.dispatch_operator/2`, `gate_evidence/2`). In this order: (1) `RunPrMerge.observe_head/3` reads the PR from GitHub and compares the NAMED head with GitHub's (`{:head_sha_mismatch, named, live}`); (2) the project's policy is read now through `PrEvidence.project_policy/1` (an unknown run or project, or a projection that does not answer, is `{:policy_unavailable, _}`, never gate off); a nil policy is refused `:gate_off_not_acknowledged` unless the payload carries `acknowledge_gate_off: true`, in which case it is stamped as gate off and nothing else happens; (3) `KeyStore.require_durable/0` again (a gated approval on a non-durable store is `{:store_not_durable, note}`); (4) a nonce (16 random bytes, hex-encoded), and the batch of `PrObservation.commands/6` with `force: %{nonce, now_ms}`: `run.pr.update`, a `run.pr.checks` with `source: "gate"` and the nonce as `observation_ref`, and `run.pr.risk` when needed, each dispatched with `dispatch_system/2` and its own 5 s bound; a rejected or timed-out command refuses the approval `{:evidence_not_recorded, type, reason}`, logs at error and emits `[:foreman_server, :merge_gate, :evidence_refused]`; (5) it replaces any caller-sent `evidence` with `%{policy: nil | %{required, version}, checks_ref: nonce | nil, now_ms}`. `dispatch_system/2` refuses `merge_approve` and `run.pr.waive_evidence` with `{:operator_only, type}`, so a system caller cannot hand the aggregate a stamp nobody checked.

**What the aggregate does with it** (`Run.decide_evidence/4`, after `validate_approval/1`, before `PrGate.record_approved`). It runs over the PR record of the repository NAMED (`state.pr_watch[merge_pin/pr_url]`): a non-nil policy needs a non-blank `checks_ref`, the policy version is re-derived from the stamped list, and a record whose checks observation carries another `checks_ref` reads `stale`. `PrEvidence.evaluate/2` is pure; a status other than `off`, `eligible` or `waived` appends nothing and returns `{:error, {:evidence_ineligible, head_sha, codes}, detail}` (HTTP 422, `error` `evidence_ineligible`; `detail` is `%{status, head_sha, policy_version, checks_ref, now_ms, waived, waiver, reasons, inputs}`: `waived` is a list of code STRINGS (`reason_codes/1`), `waiver` is the waiver record the evaluator applied or nil, and only `reasons` carries `%Reason{code, subject, detail}` structs). `MergeGateApproved.evidence` records the decision (`status`, `policy_version`, `required`, `checks_ref`, `now_ms`, `waived`, and the eight `inputs`: `checks_head_sha`, `checks_observed_at`, `evidence_digest`, `checks_ref`, `findings_head_sha`, `findings_digest`, `risk_head_sha`, `risk_digest`); in `inputs`, `checks_ref` is the gateway's nonce (`ctx.checks_ref`, nil only for a gate-off stamp), not read from a record, and each other input is nil when the PR held no such record. `run.pr.merge` is unchanged: it re-checks only that the PR is open and that its head is the approved one (`head_moved_since_approval`), so a check that turns red on the same head after approval still merges (the approval is a point-in-time decision, G-20). The aggregate cannot tell a forged `policy: nil` stamp from the gateway's: the protection is that the only route that stamps is `dispatch_operator`, but code that calls `CommandRouter.dispatch/2` directly is not stopped (G-05).

**Evidence records and their heads.** `evidence.checks` (from `run.pr.checks`: up to 100 checks, `checks_truncated`, `required`, `policy_version`, `evidence_digest`, `source` `watch|gate`), `evidence.findings` (system-only `run.pr.findings` -> `ReviewFindingsRecorded`; keeps its OWN head across a head move), `evidence.risk` (system-only `run.pr.risk` -> `PrRiskRecorded`; its own head too), `evidence.waiver` (operator `run.pr.waive_evidence` -> `PrEvidenceWaived`), `evidence.report` (system-only `run.pr.comment_published` -> `PrCommentPublished`; `PrReportRequested` from the operator `run.pr.publish_report`) and `evidence.delivery_issue` (`PrReadyFailed`). A head move (`PrUpdated`, `PrReady`, `PrChecksChanged`, `PrReviewChanged` with another `head_sha`) resets the current-head observation fields and voids a waiver for another head; each record is compared with the DECIDED head, so a record for another head reads `other_sha`, `findings_other_sha` or `risk_other_sha`. The evaluator reads reasons in this closed set: `no_checks_configured`, `missing`, `failing`, `pending`, `stale`, `skipped`, `other_sha`, `checks_truncated`, `findings_absent`, `findings_malformed`, `findings_legacy_format`, `findings_other_sha`, `risk_missing`, `risk_other_sha`, `risk_high`, `evidence_unreadable`. Waivable: `no_checks_configured`, `missing`, `skipped`, `findings_absent`, `findings_legacy_format`, `findings_other_sha`, `risk_high` (`PrEvidence.waivable_codes/0` is the one list). Never: the rest. A skipped or neutral check run does not pass unless its entry sets `allow_skipped`; a required entry that falls outside a truncated rollup is `checks_truncated`, not `missing`; a freshness window is a display label (900 s, `checks.old`), never a reason.

**Risk and report.** The risk level is `PrRisk.Rubric` version `1`: machine inputs (checks, changed files and lines: 10/25 files and 200/800 lines are the thresholds, sensitive-path table v1, base branch) set the floor; the findings and the review agent's judgement (`FOREMAN_RISK_JUDGEMENT` block) can only raise it; missing, malformed, other-head or incomplete inputs are HIGH (so are required checks not passing, waived or unreadable, a missing judgement, unresolved critical or major findings, a sensitive path and a large PR). A recorded HIGH for the decided head refuses the approval as the reason `risk_high`, which is waivable with a recorded reason (AC-003-2); only LOW and MEDIUM pass, a level the evaluator does not recognise is the never-waivable `evidence_unreadable` (`ineligible`, not `unknown`), and a missing or other-head risk RECORD refuses (`risk_missing`, `risk_other_sha`, never waivable). A PR refused for a check or findings reason is also HIGH, so a waiver for that reason approves it only when the same waiver names `risk_high`. The report is one comment per run and PR (marker first line `<!-- foreman:pr-report v1 run=<run> head=<sha> digest=<digest> -->`), published by `PrReport.Publisher` on `PrRiskRecorded` for a gated, open, watched PR; the head, digest and level come from the record, free text is redacted with the project's secrets BEFORE it is cut to 500 characters and neutralised, and a secret that still survives refuses the publication (`redaction_failed`, nothing written). Agent text in the findings, the judgement and the report is untrusted: every renderer must escape it. The effect class is `pr_comment` (key `effect:pr_comment:<run>:<head>:<digest>`, repeatable, never blocks a run, reconciler `done` only for the token user's OWN comment whose first line is the marker).

**Agent-authored claims.** The findings block and the judgement are written by the coding agent. The server observes that exactly one counted marker pair exists, parses it and names a head; what it says is the agent's claim. An agent that controls the artifact can understate both (`findings: []`), and the same artifact chooses the PR's head branch (a whole-line `FOREMAN_BRANCH=` declaration at column 0 outside a fence, the one form `AutoPR.branch_override/1` reads), so the gate is not a defence against such an agent; the operator's approval is (G-04). A line is a marker only at column 0, alone, outside a code fence: a quoted marker line goes inside a fence, and an unfenced column-0 quote reads `multiple_blocks`. In the findings block that makes the record `malformed` (`findings_malformed`, never waivable; only the old bullet format, `legacy_format`, reads the waivable `findings_legacy_format`); in the risk judgement block it only makes the judgement `malformed` (no level is used, the rubric reads it as HIGH) and leaves the findings record alone (`pr_risk.ex`, `parse_judgement/1`). The exit is a new run, because no command re-runs a completed run's review (G-17).

**Enabling `required_checks` for a project, and the order** (TRD section 13, "Enabling gating for a project"). (1) `foreman init --force` (posts `POST /api/admin/workflows/install`): it overwrites the installed workflow manifests and prompts with the bundled ones (a locally edited installed prompt is replaced), so new runs write the JSON findings block; a run that completed before the refresh carries the old bullet format and reads `findings_legacy_format` (waivable; nothing re-runs it). (2) Durable store: `config :foreman_server, :jido_ecto, enabled: true` plus `JIDO_CHECKPOINT_DATABASE_URL` (the shipped switch `:require_durable_store_for_gating` is `true` in `config/config.exs`, `false` in dev and test; the jido_ecto default is `false`, so a production deployment is refused until the store is on). Setting the setting on a non-durable store is refused `{:store_not_durable, note}` (HTTP 422, the note says `no repo is configured` or `configured but unreachable`); `foreman doctor` shows the store line and a `Phase 1 gating` line. (3) The PR monitor (`FOREMAN_PR_MONITOR_ENABLED=true`) or the webhook, if status should change without an approval; the gate does not depend on either (the doctor `pr_observation` row warns for a gated project when neither is on). (4) `foreman doctor`. (5) `foreman project update <id> --required-checks '<json>'`, then `foreman run prs <run-id>` for the first PR: `eligibility` must show. Rollback of the setting: `--clear required_checks`; the next approval reads it as unset, so it reads no evidence and is refused `:gate_off_not_acknowledged` unless the operator passes `--acknowledge-gate-off` (recorded as `MergeGateApproved.gate_off_acknowledged`), publication stops, events already written stay. A binary rollback after PR 3 is not verified safe (older builds are expected to ignore unknown events as no-ops, read from source only); replay a copy of the event log under the older build first, or roll forward.

**Rollback boundary (gate-off acknowledgement, risk digest; G-28).** An approval recorded with `gate_off_acknowledged` (AC-001-3) and a waiver recorded with `risk_digest` (AC-003-2) carry a field a build that predates them does not declare. `EventCodec` rejects undeclared keys, but a grep of `EventCodec` in `packages/foreman_server/lib` finds no caller that decodes `MergeGateApproved` or `PrEvidenceWaived`: the Run aggregate, `PrWatchFold`, `PrEvidence` and `Overview.PrFold` read raw payload maps. So an older build is expected to replay them, as a reading of source and not a run (an earlier version of this paragraph said the opposite; that was withdrawn). Rolling back past #889 has a certain cost regardless: the older build has no `gate_off_not_acknowledged` refusal, so a gate-off approval is accepted with no acknowledgement and none recorded; rolling forward again restores what the newer build recorded, since the events keep their keys. Where a copy of the log can be taken, replay it under the older build before relying on a rollback.

**Operational failure modes and what to do.**
- *Refusal at approval* (`{:evidence_ineligible, head, codes}`, HTTP 422): the reasons are in `detail`; fix CI or push, waive a waivable one (`foreman run waive-evidence`: needs the gate still `pending`, an allowlisted approver, non-empty waivable codes, a reason of 1..500 characters, the LIVE head; the gateway stamps the policy version itself), or approve again, which observes afresh. A PR refused for a check or findings reason also carries `risk_high` (the rubric reads those inputs as HIGH), so that waiver must name `risk_high` too. A waiver is lost when the head moves or `required_checks` changes; a second waiver replaces the first. `{:evidence_not_recorded, type, reason}`: the observation could not be recorded in its 5 s bound: retry. `{:head_sha_mismatch, named, live}`: name the head GitHub shows. `{:store_not_durable, _}`: the store is not durable (also at approval). `:gate_off_not_acknowledged` (HTTP 422 `{"error": ":gate_off_not_acknowledged", "message": ...}`): the project has no `required_checks`, so no evidence was checked; to approve anyway pass `foreman run approve-merge --acknowledge-gate-off` (payload `acknowledge_gate_off: true`), which is recorded on the approval as `gate_off_acknowledged`.
- *Waiver replacement and `risk_high`*: a new `run.pr.waive_evidence` REPLACES the earlier waiver, so its reasons list must name every code still to be waived (`risk_high` together with the check or findings reason). A waiver that names `risk_high` records `PrEvidenceWaived.risk_digest` (`PrEvidence.risk_digest/2`, the digest of the risk record classified for the waived head, nil without one) and covers `risk_high` only while the current risk record has that digest. The digest covers the level, rationale, evidence (check status), unresolved finding descriptions and the normalised judgement including its free text, so any change of the risk record (base, findings, judgement text, check status) while the head stays, even a re-worded judgement at the same level, uncovers `risk_high` again and the operator re-waives. A risk level the evaluator does not recognise reads as the never-waivable `evidence_unreadable`.
- *`unknown`*: in the status DTO, `eligibility.status unknown` with reason `evidence_unreadable` means the policy or the checks record cannot be read, never off or eligible; an unreadable or unrecognised risk LEVEL is not `unknown` but `ineligible` with the never-waivable reason `evidence_unreadable`. At approval the two are different refusals: an unreadable policy (or an unknown run or project) is `{:policy_unavailable, _}` (`command_gateway.ex` `gate_evidence/2`), an unreadable record is `evidence_unreadable`; both refuse the approval and neither can be waived. `GET /api/runs/:id/prs` answers HTTP 503 `{"error": "projection_unavailable", "status": "unknown", "run_id", "cause"}` (`timeout|noproc|crashed`) when the read model does not answer, MCP `foreman_pr_status` the tool error `projection_unavailable`, the dashboard says "PR evidence unknown", and the Overview counts every thread with a pending gate as `evidence_blocked` while the policy source is down.
- *Boot stop*: `ProjectionStore.init/1` reads the whole event log once; a failed read stops it at once with `{:event_log_read_failed, reason}` (no retry), the supervisor restarts it at most 50 times in 10 seconds (`Application.supervisor_opts/0`) and then the application stops, so a database outage longer than that stops the whole server (G-18). A never-initialised database starting empty is not verified.
- *Publisher refusals*: `PrCommentPublished` with `status: "refused"` and `reason` `redaction_failed`, `effect_refused` or `gh_failed` (or `publisher_error`) is recorded in `evidence.report` and shown by `foreman run prs`; it is never retried automatically. `foreman run publish-report <run-id> [--pr <url>] [--repo-id <id>]` (`run.pr.publish_report`, operator-only, no head, digest or level in the payload) records `PrReportRequested`; the publisher then acts only for a gated project, an open watched PR and the PR's CURRENT risk record, otherwise it publishes nothing and logs the reason once at info (`ungated`, `policy_unavailable`, `risk_not_current`, `already_reported`, ...). An accepted request is not a posted report. A start-up scan publishes missed reports (up to two at a time, a failed read retried three times, the queue in memory).
- *Effect-key refusals* (not gate-specific): `{:effect_undecided, key}` before the sweep has decided a key, `{:effect_unresolved, key}` after it; `{:pr_lookup_mismatch, url, expected, actual}` from the operator's Create PR for a PR of this repository with another head (never adopted, a fork's PR is ignored). The `pr_create` boot-sweep reconciler asks `gh pr list --head <b> --base <b> --state all --json url,number,state,isCrossRepository --limit 100`: none or only forks' PRs is `not_done`; any PR of this repository in any state (even with another head) is `done` (G-02); a full list of 100 with none of this repository's, or an unreadable or incomplete answer, is `unknown`. `foreman doctor` lists the keys with `key_status`, `decision` and `writer`.
- *`gh_unexpected_payload`*: `GitHub.PrStatus` refuses a COMPLETED check run with an absent or zero `completedAt` and a check or context with a blank name; nothing is recorded from that read and the approval's own read of the PR returns that error.

**What is not established** (short; the record has the list). The scripted GitHub of the adversarial suite is checked against one recorded status payload only (G-03); no test enforces that a mutation probe was run (G-07); the risk level now refuses as the waivable `risk_high` (only LOW and MEDIUM pass; an unrecognised level is the never-waivable `evidence_unreadable`) and the findings and judgement behind it are the agent's claims (G-04); `run.pr.findings` can create a phantom `pr_watch` record (G-01); a status-context check has no creator and no completion time (G-13); thresholds and the sensitive-path table are accepted proposals, not measurements (G-22); the findings digest does not include the head, which affects the status view only because an approval re-records risk (G-27); whether an older build replays `MergeGateApproved` with `gate_off_acknowledged` or `PrEvidenceWaived` with `risk_digest` is expected yes from source and not run (G-28).
