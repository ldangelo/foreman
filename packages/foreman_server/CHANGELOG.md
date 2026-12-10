# Changelog — foreman_server

## Unreleased

### Fixed

- **A degenerate turn can no longer leave a junk plan that passes the artifact gate
  (foreman-oilgv).** A `fix` plan phase finished `completed` with an 83-byte `PLAN.md` holding only
  a JSON fragment, which passed the presence check (non-empty, readable), and the fix phase would
  have implemented it literally. A phase on the `fix-plan.md` prompt now fails with
  `{:phase_artifact_malformed, path, {:missing_sections, names}}` when its plan lacks any of the six
  sections the prompt mandates. Matching is tolerant (heading or bold label; case, numbering,
  punctuation, singular/plural and articles ignored; `Unknown` bodies count), the count is not
  (all sections). The prompt-sanctioned one-line `Blocked: ...` plan passes. The plan only is gated:
  FIX_REPORT.md and the other reports keep the presence check, because a strict `fix.md` gate would
  have failed 15 of 21 real FIX_REPORT.md files (final-turn chatter from runs whose code was fine,
  and reports in other shapes) and the report does not feed the PR body. Custom prompts keep the
  presence check too, and a test ties the prompt's `## Output` list to the validator so they cannot
  drift.

- **A run cancelled while its executor is still inside the provider claim no longer leaves its
  bead `in_progress`.** The cancel's hand-back found the claim unsettled (`:not_held`), the claim
  then completed and the run stopped on the cancel intent, so the bead stayed `in_progress` until
  the next boot reopened it and `BeadsWatcher` retried the cancelled task unasked. After the claim
  settles, the executor now checks the cancel intent and hands the bead back itself, under the same
  keyed `fail` effect as `BootReconciliation` (whichever runs second dedupes). A provider error is
  logged and never changes the run's cancel flow. A hand-back that fails (for example a Beads
  lease-contention timeout) still leaves the bead `in_progress`: the next boot reopens it and
  `BeadsWatcher` retries the task, the same limit as the boot-path hand-back. No new commands or
  events.

- **A cancelled run no longer leaves its bead `in_progress`, so the cancelled task is not run
  again unasked.** A cancelled run's executor stops without the provider's `fail`, so the bead
  the run had claimed stayed `in_progress`. The next boot reopened it as an orphan, and
  `BeadsWatcher` read that `open` line, newer than the failure, as the operator's re-open: it
  retried the cancelled task and started a new run. The acknowledgement of a cancel now also
  hands the issue the run claimed back to the task provider, as a failed run does: a Beads bead
  goes `blocked` (transition comment `foreman-run-cancelled:<run_id>`), a Kata issue is
  reopened, commented `run cancelled` and released. It is the same keyed `fail` effect a failed
  phase writes, run by `BootReconciliation` in a process of its own (never in the Dispatcher),
  on the Dispatcher path, the deferred scan and the boot orphan scan, and only for a
  `provider_tracked` task whose run still holds the issue: its `claim` effect completed and neither
  its `complete` nor its `fail` did. A run that never claimed it (waiting for a run slot, or
  cancelled before its executor claimed) leaves the issue as it is, and a run whose own failure
  or completion already handed it back is not handed back twice. A refused or failed hand-back is
  logged and leaves the issue as the provider has it. Re-opening the bead
  (`br update <id> --status=open`) is the deliberate retry. A bead that an earlier cancel left
  `in_progress` is not handed back retroactively: the next boot reopens it and, when its task
  is `failed`, `BeadsWatcher` retries it, so block it by hand (`br update <id> --status=blocked`)
  before then if its task should not run again.

- **Cancelling a run now settles its task.** `run cancel` left the run's task `in_progress`
  for good: a cancelled run's executor stops without a terminal task command and nothing else
  moved the row, so it kept reading as live work and a re-opened bead was never retried. The
  acknowledgement `run cancel` already sent for the task (`task.run_terminated`) now carries
  `outcome: "cancelled"`, and the one `TaskRunTerminated` event that records it also takes
  the task to `failed` (`failure_reason` `run_cancelled`; the cancel's reason stays in
  `run_terminal_reason`), still bound to the cancelled run, so `task.retry` accepts it and
  `BeadsWatcher` retries it once its bead is re-opened. The outcome follows the event type,
  never the reason text, and is set on the Dispatcher path, for a run cancelled while it waited
  for a run slot (`CommandGateway`) and by the boot orphan scan (a run whose projected status is
  `cancelled`). A run waiting for a slot has no run projection, so `task.retry` now accepts its
  task on the task's own acknowledgement of that run. A run that completes, fails, is flagged
  stuck, blocked or removed is acknowledged as before: only a cancel settles its task. A task
  whose run was cancelled earlier stays `in_progress`; retry it or update it by hand.

- **A relaunched run no longer fails when its worktree already exists.**
  `VcsAdapter.Default.create_worktree/3` ran `git worktree add` on a path that already held a
  worktree, so git exited 128 ("already exists") and the run was marked failed with
  `{:git_worktree_create_failed, 128, output}` even though that worktree still held the
  uncommitted work of the interrupted phase. It now checks `git worktree list` first: a
  worktree already registered on the requested branch is reused as-is (no reset, checkout or
  clean, and no re-run of the `.beads/` sparse-checkout exclusion) and returned with
  `reused: true`; a path holding a worktree on another branch fails with
  `{:worktree_path_unusable, path, {:branch_mismatch, branch}}` and a path that is not a
  registered worktree fails with `{:worktree_path_unusable, path, :not_a_git_worktree}`. An
  empty directory already sitting at the path is still created into (git accepts it), and a
  registered worktree whose checkout no longer resolves to its own git dir — a stale
  registration left behind by a deleted `gitdir` pointer — fails with
  `{:worktree_path_unusable, path, :worktree_checkout_broken}` instead of being reused, and so
  does one whose checkout never finished (`git worktree add` killed before git wrote its
  index, so the files it never wrote would read as deleted and the next phase commit would
  record the deletions): `{:worktree_path_unusable, path, :worktree_checkout_incomplete}`.
  `Workflow.Worktree.provision/1` answers the path and whether the worktree was reused
  (`create/1` is unchanged). For a reused worktree `RunExecutor` first reaps the agents a
  dead server left running in it, as a resume does (one that survives fails the phase), does
  not run the project's setup script again (it runs once, on a worktree it created) and,
  when provisioning a secondary repository fails, rolls back only the worktrees that call
  created: a reused worktree and its branch, which may hold the run's committed work, are
  left alone.

- **A report that merely mentions `FOREMAN_BRANCH=` no longer retargets the PR.**
  `AutoPR.branch_override/1` took the first `FOREMAN_BRANCH=(\S+)` match anywhere in the final
  artifact as the PR's head branch. Since the artifact is the agent's whole report (the entry
  below), a finding, an environment-variable contract or a quoted diff that mentioned the text
  pushed the PR from, and opened it for, a branch the agent never chose (`PrReady` and the merge
  gate resolved it the same way). The override now has one exact form: a whole line at column 0
  (trailing whitespace and a CR ignored), outside any code fence (`ReviewFindings.unfenced_lines/1`,
  the rule the findings marker lines follow), naming a valid git branch (`git check-ref-format
  --branch`, plus a refusal of a leading `+`, which `git push` reads as a forced refspec, and of
  text that is not UTF-8). The same text anywhere else declares nothing. A declaration that cannot
  be honoured is an error and never a fallback to the run's branch: `branch_override/1` now
  returns `{:ok, branch} | :none | {:error, {:invalid_branch_override, name, reason} |
  {:ambiguous_branch_override, first, second}}` (two different names are ambiguous; neither is
  picked), and `resolve_head_branch/1` passes the error to its callers, so `maybe_create_pr/1`
  opens no PR and `signal_pr_ready/2` signals no `run.pr.ready`, each logging the reason at
  `error`. No ensemble skill emits the marker today, so no skill's output changes meaning.

- **The review report the agent wrote is no longer overwritten by its chat message.** After
  every agent step `JobsiteObserver` called `ArtifactTemplate.write/4`, which replaced the
  phase's artifact file with the agent's final message. The review phases tell the agent to
  put the machine-read findings block in that file, so finalization parsed the overwritten
  copy, found no marker and recorded `findings_absent` (and therefore `risk_high`) for every
  PR, though the agent's own commit held a valid block. The observer now fingerprints the
  artifact path before the agent launches and `ArtifactTemplate.write/5` keeps a non-empty
  file whose content changed since; a file identical to that snapshot, an empty file or no file
  is written from the final message as before. Content, not mtime, decides, so a file a
  checkout just touched is not mistaken for the agent's. The same holds for every phase whose
  agent writes to its artifact path (the plan, fix and assess reports too): the recorded
  artifact, its archive copy and its digest are now the agent's file, not its final message.

- **A description-only task reaches the worker.** The bundled `discover.md`, `fix-plan.md`,
  `fix.md`, `implement.md`, `verify.md`, `review-coderabbit.md` and `review-repo-rules.md`
  prompts now render the dispatched task's title and
  description as their own `Task Title` / `Task Description` sections, and `fix-plan.md` stops
  with `Blocked: no issue description supplied` only when neither a Task Prompt nor a Task
  Description section is present — a task carrying only a description used to block. The new
  `{{task.title}}` / `{{task.description}}` template keys are the empty string when the run
  carries no task. Installed copies under `~/.foreman/workflows` stay stale until the operator
  refreshes them (`foreman init --force`, or `foreman workflow install`).

- **The review section of a PR body is never only the missing-evidence note.** An absent,
  malformed or unreadable review block still said "not a clean review" and nothing else, so a
  reviewer had nowhere to go. `ReviewFindings.pr_section/2` now takes a
  `ReviewFindings.Context` (`artifact_path`, `run_id`, `phase_name`, `repo_root`) and each of
  those states names the run (and the phase for a phase PR) and the review report: a Markdown
  link when the report is repository-relative (inside `repo_root` or under `docs/reports/`),
  otherwise an inert code span of its basename, never the absolute host path.

- **A blocked task no longer loses its queued run at slot promotion.**
  `Workflow.Dispatcher` treated a `"blocked"` task as non-startable, so promoting a queued run
  whose task was blocked released the slot and dropped the waiter. The release reason
  `"task_blocked"` is not a capacity-freeing one, so nothing re-dispatched the run. `"blocked"`
  is a recoverable status (`Aggregates.Task` accepts `"blocked" -> "open"`), so it is no longer
  non-startable: promotion now starts the run for a blocked task instead of dropping it.

- **A slow aggregate actor no longer kills the process that sent it a command.**
  `CommandRouter.dispatch/2` let the `GenServer.call` timeout exit escape, so the Overwatch
  `Tracker` (and every live worker with it), the `BeadsWatcher` and a `RunExecutor` that had
  finished its last phase died with `{:timeout, {GenServer, :call, ...}}`. It now returns
  `{:error, %ForemanServer.CommandTimeout{aggregate_id, command_type, timeout_ms}}` (only that
  exit is caught; the command's outcome is unknown, sending it again with the same
  `command_id` is safe) and logs a warning. `Tracker.heartbeat/3` and
  `Tracker.dispatch_lifecycle/3` return the same error when the Tracker does not answer in five
  seconds, so a worker no longer dies on a slow Tracker (`:worker_died_no_result`): output and
  heartbeats are dropped with a warning, every other worker event is logged as an error.
  `RunExecutor.claim/4` and `complete/5` return `BeadsDbLease.ReleaseError` (a lease that could
  not be released) as `{:error, error}`, so a lease timeout at run completion fails the run
  loudly (`{:finalize_run_failed, ...}`) instead of killing the executor with the run
  `in_progress`. The slowness of the lease actor itself is not addressed here.

- **A run whose `run.fail` is rejected with `{:not_found, :run, _}` no longer retries forever
  and keeps its run slot.** The run aggregate does not exist, so `run.fail` can never be
  accepted and there is no stream to write `RunFailed` to. `RunExecutor`'s terminal-dispatch
  retry treated the rejection like a transport error and retried it every 60 s with no ceiling,
  so the executor never stopped and, with no `RunFailed` for the Dispatcher to release it from,
  the run kept its slot. The retry now gives up on that rejection at its third attempt: it logs
  one error, releases the run's slot itself (`RunSlots.release_command/3`) and the executor
  stops. Every other rejection keeps the fast-then-slow retry, and `{:run_terminal, _}` still
  stops at once. No terminal event is written, so the run still reads non-terminal in the
  projection; why its aggregate was missing is not addressed here (foreman-j9sf8).

- **The idle-tail poll test no longer fails at random.** `jido_harness_worker_live_output_test.exs`
  ("an idle tail asks the run one cheap question per poll period") counted every `Run.info/1`
  the traced harness run received, but `Jido.Harness.Retention` calls `Run.info/1` on every run
  once a minute (its first sweep is 60 s after boot: the hosted-CI failures fell at +60 s and
  +120 s into a run), so a sweep inside the test's second read as an early poll (`idle_2 - idle_1`
  of 33 ms against 200 ms). The trace was also switched on while the tail's first round could be
  under way, so its `info` was sometimes missed and the expected call list was one call short.
  The test now counts only the tail's own calls (by sender) and measures the poll period from
  the tail's `replay` of the output; it makes one foreign `Run.info/1` on purpose, so the filter
  is exercised on every run. The tail itself waits the full 250 ms poll period after every
  round: there is no production change.

- **The BootReconciliation startup-deferral test no longer fails at random.**
  "run_terminated/2 defers dispatch when CommandRouter is not registered" took the
  `CommandRouter` out of its supervisor while `BootReconciliation` could still be dispatching
  through it. The module starts the process in `setup_all`, and `init/1` continues into a boot
  pass that releases the Beads leases other test files leave held (`beads_db_lease:/tmp/cg-ic-*`,
  from `command_gateway_test.exs`), so the first test ran beside it; a scan an earlier test cast
  and did not wait for is the same overlap. An aggregate Actor sends its append to the router by
  name, so with the router gone the send raised (`Aggregate.Actor.append_and_commit/7`), the
  Actor died, the `lease.release` call exited with it and `BootReconciliation` died mid-scan, so
  the test's own `flush_boot_reconciliation/0` exited (CI run 45300859440, partition 2, seed
  253260; a router that dies between the Actor's send and its reply times the call out instead).
  The same overlap fails the orphan-scan tests' 1 s deadline when one of them runs first and the
  pass is slow. `setup_all` now waits for the boot pass, and the deferral test suspends
  `BootReconciliation` (`DispatcherQuiesce.suspend!/1` answers once the message being handled is
  done) while the router is removed and resumes it after, so everything it handles from then on
  takes the deferral branch. There is no production change: `BootReconciliation` starts before
  the router in the supervision tree, so its readiness check only ever sees the router appear,
  and an Actor that finds no router crashes on the send by design (`Keeper`,
  `CommandRouter.dispatch/2`).

### Added

- **Kata task provider.** `ForemanServer.TaskProviders.KataAdapter` implements the
  `ForemanServer.TaskProvider` behaviour over the `kata` CLI (provider id `kata`,
  capability contract `kata.capabilities.v1`, storage scheme `:cli_process`). A
  project selects it with `task_provider: "kata"` and a `config.cwd` pointing at
  its Kata workspace; the Go CLI sends the registered path as `config.cwd` for
  `foreman project update --task-provider kata`.
- Declared operations (`capabilities/0 .supports`, in the registry's transition
  vocabulary): `create`, `claim`, `close`, `reopen`, `annotate`, `set_priority`,
  `set_assignee`, `list_dependencies`, `add_dependency`, `remove_dependency`
  (`set_assignee`, `list_dependencies` and `remove_dependency` have no callback,
  as in Beads). `claim`, `complete` (`kata close --done`
  with typed evidence) and `fail` (status, `kata reopen`, an idempotent
  `kata comment`, then `kata unassign --expect-owner <actor>`) run through the
  provider-generic `RunExecutor` lifecycle with no Kata-specific branch.
- `SystemKataRunner`, the only module that spawns `kata` (a Port, with timeout and
  process-group cleanup), behind the `ForemanServer.TaskProviders.KataRunner`
  behaviour. The runner is resolved at call time from the `:kata_runner` application
  env.
- `ProviderError` codes for Kata, built through one factory
  (`KataAdapter.BuildProviderError`) with an allow-listed context so no assignee,
  description or stderr text can reach events, logs or telemetry.
- `foreman doctor task_provider` (`ForemanServer.CLI.run(["doctor", "task_provider"])`)
  reports Kata availability, `kata_version`, `warnings` (`KATA_VERSION_OUT_OF_RANGE`,
  `KATA_VERSION_UNPARSEABLE`, `KATA_VERSION_REQUIREMENT_INVALID`, `CWD_MISSING`,
  `PROVIDER_MISSING`) and a `sample_list` probe; the accepted range is the
  `accepted_kata_versions` config key.
- Registry: a provider's `capabilities/0` is validated at boot (telemetry
  `[:foreman_server, :task_provider, :registry, :invalid_capabilities]`) and a
  project's provider routes by its storage binding (`cwd` for `cli_process`,
  `database_path` for Beads). A same-provider `project.update` keeps its stored
  config; a provider switch must carry the target scheme's key.

### Changed

- The generic claim path already re-claimed once on `NOT_CLAIMABLE` and emitted
  `[:foreman_server, :task_provider, :claim, :lost]` on a second refusal; it now
  treats `CLAIMED_BY_OTHER` the same way, which also applies to Beads' refusal.
  A lost claim fails the run before any agent is dispatched.
- `TaskProvider.complete/5` accepts an optional `commit_sha`, computed at close from
  the run's own commits (`base_ref..HEAD`, newest first); no sha is sent when the run
  made no commit.
- `foreman doctor task_provider` resolves its Kata runner at call time, like the adapter.
- A phase PR is titled with the run's task title when it has one, then the first
  conventional-commit subject among the run's commits (`fix:`, `feat:`, …), then the legacy
  `feat(phase): <phase>`; `Workflow.PhasePR.Request` gains an optional `task_title`, and a
  `git log` that fails only costs the subject fallback (warned, the PR still opens).
- Dependency versions with published security advisories are bumped, in `mix.lock` only (no
  `mix.exs` requirement changed): `plug_crypto` 2.2.0 → 2.2.1, `db_connection` 2.10.2 → 2.10.3,
  `jose` 1.11.12 → 1.11.13, `jsv` 0.22.0 → 0.28.1, `mint` 1.9.3 → 1.11.0, `decimal` 3.1.1 →
  3.2.0 and `hpax` 1.0.4 → 1.1.0 (required by `mint`). `mix hex.audit` reports 18 fewer
  advisories for `foreman_server` (four HIGH: two in `mint`, one each in `db_connection` and
  `jose`). `packages/jido_harness` takes the same `mint`, `decimal` and `hpax` in its own lock
  and vendored `deps/`, which clears its 7. `erlexec` stays at 2.3.4: retired upstream, patched
  in-repo on purpose (`packages/jido_harness/UPSTREAM_PIN.md`). No operator-visible change.
- `ex_mcp` 1.0.0-rc.8 → 1.8.1. Hex retired rc.8 for GHSA-22m7-hr37-pxg3 and names 1.6.2 as the
  fix, but 1.6.2 is itself retired (GHSA-2q9v-qvwf-3m8w, GHSA-jrw4-h7gq-x4cj; 1.7.2:
  GHSA-5vm6-rrjx-3496), so the target is the newest release. `jido_mcp` (the Sunstone fork,
  already at its HEAD) requires exactly `1.0.0-rc.8`, hence a new `{:ex_mcp, "~> 1.8", override:
  true}` in `mix.exs`. ExMCP's own requirements also move `cowlib` 2.18.0 → 2.22.0 in
  `mix.lock` (the `mint`, `decimal` and `jose` floors it sets are met by the previous bump).
  Nothing in `lib/` calls ExMCP or `Jido.MCP` (`ForemanServer.MCP` is built on Anubis);
  `ex_mcp` runs only as a dependency application of `jido_mcp`. No operator-visible change.
- Second round of advisory bumps, `mix.lock` only (no `mix.exs` change; `ex_mcp` stays 1.8.1):
  `cowboy` 2.17.0 → 2.21.0 (with `ranch` 2.4.0), `ecto` 3.14.2 → 3.14.3, `ex_aws` 2.7.0 → 2.8.2,
  `ex_aws_s3` 2.5.9 → 2.6.1, `idna` 7.1.0 → 8.0.0, `lazy_html` 0.1.12 → 0.1.16, `phoenix` 1.8.9 →
  1.8.17, `phoenix_html` 4.3.0 → 4.4.0, `phoenix_live_view` 1.2.8 → 1.2.15, `plug` 1.20.3 → 1.20.4,
  `postgrex` 0.22.3 → 0.23.0 and `ssl_verify_fun` 1.1.7 → 1.1.9, plus the transitive `castore`,
  `elixir_make`, `finch`, `fine`, `nimble_options`, `nimble_pool`, `phoenix_pubsub`,
  `phoenix_template`, `req`, `telemetry` and `websock_adapter`. `mix hex.audit` now reports only
  the retired `erlexec`. `packages/jido_harness` takes the same `finch`, `req`, `telemetry`,
  `nimble_options` and `nimble_pool` in its lock and vendored `deps/`; `erlexec` stays at 2.3.4
  (patched in-repo). No operator-visible change.

### Fixed

- A run that stops (failed, cancelled, flagged stuck, removed or paused) no longer leaves a live
  Overwatch worker, and the `pi`/`claude` process under it, writing into its worktree.
  `Workflow.Dispatcher` stops what the Overwatch registry still lists for the run once the
  worker has had a wind-down to finish by itself (`WorkerSupervisor.stop_run_workers/1`;
  `RunControl` cannot do it, the executor wipes it when it stops). `LaunchWorker` stops its
  worker and `JidoHarnessWorker.terminate/2` cancels its harness run (`Driver.stop/2`), so a
  worker that dies takes its agent with it. `Overwatch.start_phase/2` refuses a second worker
  for a run that has one alive (`{:worker_already_running, run_id}`).
