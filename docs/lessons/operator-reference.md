# Operator reference — server, projects, task lifecycle, CLI, workflows

> Archived from the former monolithic `AGENTS.md` (2026-10-18), with accuracy corrections from the PR #561 review, to keep the always-loaded agent context small. Starting/stopping the server, task lifecycle, Go CLI surface, workflow install.
> Section-number references inside (e.g. "section 4", "§5.4") point at the pre-split `AGENTS.md`; the §5 rules are summarised in `AGENTS.md` and full text is in `typed-boundaries-full.md`.

## Operator Reference

### Auth postures (deliberately different per surface)

Which surfaces fail closed when `:api_bearer_token` (`FOREMAN_API_OPERATOR_TOKEN`) is unset, and which do not. The asymmetry is intentional; do not "fix" it as part of unrelated cleanup.

|Surface|Plug / verifier|Token unset|
|---|---|---|
|`/api/*` (commands, projects, tasks, runs, queue, `/admin/workflows/*`)|`Plugs.BearerAuth` then `Plugs.SeatRoleGate`|`401` unless `:api, allow_insecure_local: true` (`test` config sets it; `dev` and `config.exs` keep it `false`, so dev needs `FOREMAN_API_OPERATOR_TOKEN`; a release can opt in with `FOREMAN_API_ALLOW_INSECURE_LOCAL=true`). A configured operator token is always enforced. Two credentials: the operator token (`FOREMAN_API_OPERATOR_TOKEN`, full access) and an optional restricted seat token (`FOREMAN_API_SEAT_TOKEN`, see "API roles" below)|
|`/api/jobsites`|`Plugs.RequireAuthenticated` (`:jobsite_api` pipeline)|`401`; also needs `:jobsites, allow_remote_start: true` to start anything (`POST /api/jobsites/template` starts nothing and needs only the token)|
|`/dashboard`, `/dashboard/runs`|`Plugs.RequireAuthenticated`|`401`|
|`/mcp` and stdio|`MCP.Auth`|refuses unless `:mcp, allow_insecure_local: true` (`false` in dev, `config.exs` and test). A configured operator token is always required, even with the opt-in (before 2026-12 an opted-in node let a token-less request through whatever was configured). Operator token only: the seat token is rejected|
|`/webhooks/github`|HMAC (`VerifyGithubSignature`)|refuses every delivery|

### API roles (operator and seat)

`Plugs.BearerAuth` resolves the caller to a role and assigns `conn.assigns.api_role`; `Plugs.SeatRoleGate` enforces it. Both credentials are compared in constant time. The operator token goes in `Authorization: Bearer <token>` (or `?token=` for narrow tooling); the seat token goes ONLY in the `Authorization` header: a seat token in `?token=` is just a wrong token (the plain `401 {"error":"unauthorized"}`, nothing says which credential matched).

|Role|Credential|May|
|---|---|---|
|`:operator`|`FOREMAN_API_OPERATOR_TOKEN` (`:api_bearer_token`); also the insecure-local opt-in when no token is configured|everything|
|`:seat`|`FOREMAN_API_SEAT_TOKEN` (`:api_seat_token`), optional|`GET`/`HEAD` on any `/api` route, and `POST /api/commands` for exactly `task.create` (without `auto_approve`: that approval is operator-only, so a seat uses `foreman run submit --auto-approve=false` and an operator then runs `foreman task approve <task-id>`), `run.cancel`, `run.pr.fix_ci`, `run.pr.address_comments`, `run.pr.resolve_conflicts` (`CommandGateway.seat_command_types/0`)|

Two layers enforce the seat scope, and they share one rule. `Plugs.SeatRoleGate` holds only the body-independent part: a seat may `GET`/`HEAD` any `/api` route and `POST /api/commands`; every other write (`threads/*`, `/admin/*`, memory/library/secret/environment writes, project adoption, ...) is refused `403 {"error":"role_forbidden","role":"seat","type":null}` before the controller, including the library upload parser (before it parses a body). The plug never reads a command `type`. Which commands a seat may send is decided by `CommandGateway.dispatch_operator/3`: `CommandController` maps `conn.assigns.api_role` to a `CommandGateway.Caller` (`:operator | :seat`; there is no default caller, an absent or unknown role is refused `403 role_forbidden` with `role: null`), and the gateway refuses a `:seat` caller for every type outside `seat_command_types/0` with `{:error, {:operator_only, type}}`, before anything is validated or dispatched; the controller answers it `403 {"error":"role_forbidden","role":"seat","type":<type>}` (merge, evidence waiver, PR creation, run/project lifecycle, steering, approvals, ...). The type is matched exactly (no trimming or case folding); a seat whose request has a missing, non-string or unknown type is stopped by the controller's envelope check (`400 invalid_envelope`) and never reaches the gateway. A seat `task.create` that asks for `auto_approve` is refused too (`type: "task.approve"`): the approval it would issue is operator-only. Every other `dispatch_operator` caller (MCP tools, LiveView, coordinator, threads, adoption) passes `Caller.operator()` explicitly. A seat sets `FOREMAN_API_TOKEN` (the CLI's variable) to the seat token. The seat token is not accepted on `/mcp`, `/dashboard` or `/api/jobsites`. With no operator token configured a seat token still only authenticates as `:seat`. Every command a seat sends through `POST /api/commands` leaves one `api seat command` log line (type, `command_id`, `aggregate_id`, outcome `accepted|refused|timeout|rejected`, never the payload): the seat credential is shared and no event records who issued a command. A seat token equal to the operator token refuses to boot (`ForemanServer.ApiCredentials`), and so does a seat token with no operator token while `:api, allow_insecure_local` is `true` (every unauthenticated caller would be `:operator`, so the seat restriction would be a lie); the plug also resolves an equal pair to `:operator`, never `:seat`.

Decision history: PRD-2026-0eac69b3 AC-018-2 originally kept `/api` open when no token was set ("the `/api` pipeline's existing permissive behaviour is unchanged, but MCP fails closed") and recorded in its risk 6 that enforcing a token breaks every caller that never set one. The project owner reversed that on 2026-10-19: `/api` now fails closed, mirroring `MCP.Auth`'s `allow_insecure_local` shape but under its own key (`config :foreman_server, :api, allow_insecure_local: <boolean>`, default `false`, exactly `true` required) because the MCP key is pinned `false` in the test env while the suite calls `/api` unauthenticated. The opt-in never weakens a configured token. Rollout consequence: any deployment that never set `FOREMAN_API_OPERATOR_TOKEN` now answers `401` on `/api/*` (including `foreman init --force`'s `POST /api/admin/workflows/install`) until the token is set on the server and every client (the Go CLI sends `FOREMAN_API_TOKEN` when set) or the opt-in is enabled for a trusted local server. Still unauthenticated by design and unchanged: `/webhooks/external_trigger` and `/webhooks/operator/ingest` (keep them on a trusted network). Jobsite stays the stricter surface (no opt-in) because it runs agents on the server on behalf of a remote script.

### Starting the Phoenix Server

```bash
# From packages/foreman_server/
cd packages/foreman_server
mix phx.server
```

The server listens on `http://127.0.0.1:4766` (configured in `config/dev.exs`).
The Go CLI (`foreman`) defaults to `http://127.0.0.1:4766` — set `FOREMAN_API_URL` to override:

```bash
FOREMAN_API_URL=http://127.0.0.1:4766 foreman run list
```

### Operator run dashboard

Open `http://127.0.0.1:4766/dashboard/runs` with the configured browser bearer token (`Authorization: Bearer <token>` or `?token=<token>`) to inspect and control runs. `/dashboard` remains the Jido live dashboard. Run dashboard actions stay on the public command boundary: Stop=`run.pause` with `operator_pause`, Resume=`run.resume`, Reset=`run.reset`, Abandon=`run.remove`; Cancel, if shown, is distinct from Stop.

### Registering Beads-backed Projects

`foreman project create` / `foreman project update` require
`--task-provider-database-path <absolute-path>` when
`--task-provider=beads`; the CLI writes this as
`task_provider.config.database_path`.

### Project settings, pause and limits

`foreman project update` also sets `--goal`, `--instructions`/`--instructions-file`
(<= 16000 chars), `--thread-model`/`--thread-effort`, `--coordinator-*`,
`--max-concurrent-runs` and `--daily-thread-cap`; `--repo-allowlist <abs-path-prefix>`
(repeatable, replaces the list; `--clear repo_allowlist` turns it off) and
`--max-repos-per-run <n>` (1..1000, default 4) are operator-only containment settings
(not settable over MCP); `--pr-body-heading <heading>` (repeatable, replaces the
list; `--clear pr_body_headings` turns it off) fixes the headings a pull request
Foreman opens must carry; `--clear <setting>` removes one.
`project pause|resume|reactivate <id>` change lifecycle (`status` is not settable via
update); a paused project refuses task.create, run reservation, jobsite start and
BeadsWatcher imports with `{:project_paused, id}` while in-flight work continues.
`project delete` archives (never purges). See `docs/user-guide.md` ("Project
settings", "Pause, resume and reactivate") and `docs/decisions/project-delete.md`.

`foreman project recommend <id>` lists what a project still needs; the same list is
the first message of a new project's coordinator conversation (a `setup_proposal`),
and `/setup` posts a fresh one. If no proposal appeared: the coordinator supervisor
must be running (`config :foreman_server, :coordinator, enabled: true`, and
`setup_proposals: true`; a startup catch-up posts it for any active project whose
conversation is still empty), and the collection must have finished inside its time
budget (a failed one is logged and posts nothing, so run `foreman project recommend
<id>` to see why). `apply N` runs only a Foreman-computed command fix, never manual
advice.

### Stopping the Server

```bash
# Find the iex/mix process and kill it
ps aux | grep 'mix phx' | grep -v grep
kill <pid>
```

Or use `Ctrl+C` in the terminal running the server.

### Task Lifecycle

Tasks go through: `open` → `ready` → `in_progress` → `completed`/`failed`.

`project.reactivate` and `task.update` are also valid `POST /api/commands`
operator command types (`ForemanServer.CommandGateway.@allowed_operator_types`)
with no other narrative discussion in this file. `task.update` did have a Go
CLI verb (`foreman task update`, removed by TRD-018 below, same as
create/retry/get/list; `foreman task approve` was later re-added, and `foreman task close <task-id>` now posts `task.update status=closed`); `project.reactivate` never had one. See
`docs/user-guide.md`'s HTTP API section for the complete allowlist.

**TRD-018 (2026-09-13) deleted `foreman task create`/`approve`/`retry`/`get`/
`list`/`update` entirely from the Go CLI** (the `task` dispatch case and its
handlers were removed from `packages/foreman_cli/cmd/foreman/task.go`, which
still exists for shared HTTP helpers used by other command files; invoking
any of the removed verbs produced the CLI's standard "unknown
command" error. `foreman task approve <task-id> [--approved-by <name>]` has since
been re-added on its own — see "Approve a task" below; the others stay removed, indistinguishable from a typo). `foreman run
list/get/cancel/pause/resume/remove/reset` are unaffected. This does NOT remove the underlying `task.create`
/ `task.approve` / `task.retry` domain command types dispatched through
`CommandGateway`/`CommandRouter` — those still exist and are the mechanism
BeadsWatcher's TRD-007 auto-approval (`dispatch_new_bead/2`) uses internally
the moment a bead labeled `foreman-exec` transitions to `status: open`. What changed is the
OPERATOR-FACING entry point: Beads (`br create`, or hand-editing a bead to
`status: open` with the `foreman-exec` label) is now the sole task creation interface, not a CLI verb. The
step-by-step CLI examples below predate that change and are kept, annotated,
because the aggregate-level prerequisites and guard behavior they describe
(dependency checks, idempotent-retry exemption, archived-project checks) are
unchanged and still apply to the internal command types — only the `foreman
task <verb>` invocation syntax no longer works.

#### 1. Create a task — REMOVED, see note above

`foreman task create` no longer exists. A task is now created by a bead
transitioning to `status: open` **and** carrying the `foreman-exec` label
(BeadsWatcher's label gate skips beads with no labels or without
`foreman-exec`, leaving them open with no task created); BeadsWatcher's status gate (TRD-004) and
workflow-selection wiring (TRD-005) dispatch the internal `task.create`
command automatically. The flag/behavior notes below describe that internal
command's semantics, not a CLI you can invoke:

**Flags:** `--project` and `--title` are required; `--id` is optional
(auto-generated via the task provider when omitted). `--workflow-type`
selects the workflow manifest (e.g. `implement-trd-beads`,
`implement-trd`, `plan`). `--trd-path` is a project-relative path to a
tracked git blob, required by the CLI when `--workflow-type` is
`implement-trd` or `implement-trd-beads`, and must be committed before
approval. The CLI has no `--priority` flag; set it via a raw
`POST /api/commands` `task.create` payload (`priority`, integer 0-4) if
needed — Beads validates it as a Beads priority for
`implement-trd-beads` tasks. The MCP `foreman_task_create` helper requires
`description` for `FOREMAN_TASK_DESCRIPTION`, passes `prompt` separately for
`:prompt`-action phases, and defaults `auto_approve: true`.

`implement-trd-beads` tasks are driven by an epic bead: the workflow runs
`/skill:ensemble-beads-build <epic-bead-id> --foreman` and the run fails unless
every descendant of that epic is `closed` (see `beads-runtime-and-dispatch.md`
and the "Executing a Beads epic tree" subsection of `docs/user-guide.md`).

#### 2. Approve a task

Approval transitions `open` → `ready` and triggers workflow dispatch. Invoke it
with `foreman task approve <task-id> [--approved-by <name>]` (operator credential
only; a seat gets `403 role_forbidden`). This is how an operator starts a task a
seat created with `foreman run submit --auto-approve=false`. The prerequisites
below describe the `task.approve` command's guard behavior, also exercised by
BeadsWatcher's auto-approval dispatch:

**Prerequisites (verified against `aggregates/task.ex` and
`command_gateway.ex`):**

- The task must exist (`command_gateway.ex`'s `task.approve` clause of
  `validate_aggregate_id/1` looks it up via
  `ProjectionStore.task_projection/1`) and be `open`
  (`Task.require_approvable/1`, `task.ex:427`) — anything else,
  e.g. already `ready`/`in_progress`, is rejected as
  `:task_not_approvable`.
- The `trd_path` (if the task carries one) must be a committed git blob
  at `HEAD`.
- Every task id in the task's `dependencies` list must be a task whose
  status is `closed` (`CommandGateway.require_dependencies_satisfied/2`).
  Anything else is rejected as
  `{:task_dependencies_unsatisfied, [{id, reason}]}`, listing EVERY
  unsatisfied dependency in declaration order with its reason — a status
  string, `:not_found` for an id with no task, or `:malformed` for a
  non-binary id **or an empty string**. Note `failed` does NOT satisfy: it
  is terminal but did not produce the work the dependent task needs.

  An idempotent approval retry is exempt: when the task projection already
  records `approval_id == command_id`, the guard returns `:ok` without
  reading dependencies at all. The module docstring promises a re-sent
  command succeeds "even if the assets have since changed", and a
  dependency's status is such an asset — approve while it is `closed`, let
  `task.retry` return it to `open`, re-send the original command, and a
  guard that judged the retry would report a failure that never happened.
  The approval is already committed and the dispatch is deduplicated by
  `command_id` downstream, so there is no second event to prevent. The
  guard governs NEW approvals only.

  The `dependencies` value itself must be a list. `task.create` refuses a
  present non-list as `{:invalid_envelope, :invalid_dependencies}`; absence
  is still fine, since absent and malformed are different (§5.3). A
  malformed value already in the store from before that validation existed
  refuses the APPROVAL as `{:task_dependencies_malformed, value}` rather
  than raising in the read model: `ProjectionStore.init/1` rebuilds
  projections from the event log, so raising would turn one bad historical
  event into an application boot failure — the `WorkerStdout` failure in
  "Durable Run Logs" below, repeated.

  This mattered concretely. The read model first carried the field as
  `event.dependencies || []`, which is the shape §5.4b names explicitly:
  `false || []` yields `[]` exactly as `nil || []` does. A `task.create`
  carrying `dependencies: false` returned `{:ok, ...}`, stored `false` on
  the event, projected `[]`, and approved and dispatched with no dependency
  check at all — the same inertness this guard closes, re-entered through
  malformed input. Verified by probe before and after, not reasoned about.
  The projection now PRESERVES a non-list so the guard can refuse it;
  flattening bad data into a valid-looking default is what caused this.

  This check did not exist until it was added deliberately, and the way
  it was missing is instructive. `task.create` accepted `dependencies`
  (`task.ex:93`), `CommandGateway` defaulted it (the `task.create` clause
  of `enrich_operator_command/1`),
  the aggregate stored it (`task.ex:37,69`) and `TaskCreated` carried it
  (`task_created.ex:37`) — but `Task.require_dispatchable/1`
  (`task.ex:461-470`) reads only `status`, `run_id` and `approval_id`, and
  `ProjectionStore`'s `TaskCreated` handler dropped the field entirely. So
  the whole path existed except the read, and a task declaring
  dependencies dispatched immediately regardless of them. Do not treat the
  presence of a field on a command, an aggregate and an event as evidence
  that anything consumes it — the same lesson as `FOREMAN_ARTIFACT_PATH`
  and `foreman_queue_status`.

  It is a GUARD, not a dependency DAG: no ordering, no cycle detection,
  and no automatic dispatch when the last dependency closes. The operator
  re-approves. It lives in `CommandGateway` rather than the aggregate
  because it is inherently cross-aggregate — `Task` can see only its own
  state — and `ProjectionStore` is the read model built for that, which
  the `task.create` clause already uses for `project_projection/1`.
  Relatedly, `Task.apply_event/2` has a `TaskDependencyAdded` clause
  (`task.ex:150`) that NOTHING emits: only eight `task.*` commands are
  handled and none produces that event, so dependencies can be set at
  creation and never afterwards. Left in place rather than deleted, but do
  not read it as a working mutation path.
- Approval does **not** re-check the project's archived status —
  unlike `task.create` (`command_gateway.ex:236-239`,
  `task.ex:512-518`), no project-archived check runs on the
  `task.approve` path. No `task_provider` configuration is required
  either; that block only matters for provider-tracked (Beads-linked)
  tasks, and ad-hoc tasks approve without one.

#### 3. Monitor a task

`foreman task get <task-id>` is REMOVED (TRD-018). Use:

```bash
foreman run get <run-id>
foreman run list
```

Task statuses: `open` (created), `ready` (approved, waiting for dispatch), `in_progress` (running), `blocked`, `closed` (completed) and `failed`. There is no `cancelled` task status (it is a *run* status): `run cancel` settles the run's task to `failed` (`failure_reason` `run_cancelled`; the cancel's reason is kept as `run_terminal_reason`), still bound to the cancelled run, so the row no longer reads as live work and `task.retry` takes it back to `open`. That holds for a run still waiting for a run slot too. A run that completes or fails is settled by its own executor (`closed` / `failed`); any other end (flagged stuck, blocked, removed) acknowledges the task without changing its status. A task whose run was cancelled before this settle existed (foreman-gxxd4) stayed `in_progress`: retry it with `task.retry`, or set its status with `task.update`. A bead-backed task whose run had claimed its bead also has the bead handed back by the cancel (`blocked` with Beads, foreman-gxxd5), so the next boot does not reopen it and the watcher does not retry the task; re-open the bead to retry it.

#### 4. Cancel, pause, or resume a task/run

`foreman task retry` is REMOVED (TRD-018) — no CLI replacement exists for
retrying the internal `task.retry` command; it remains internal-only.

```bash
foreman run cancel --id <run-id> --reason "reason"
foreman run pause --id <run-id> --reason "reason"   # stop now; keep the run resumable
foreman run resume --id <run-id>                      # continue a paused run
foreman run remove --id <run-id>
foreman run reset --id <run-id>
foreman run approve-merge --id <run-id> --approver <name> --identity <github:login> --head-sha <sha> --acknowledge-gate-off  # gate-off project (no required_checks); on a gated project drop the flag
foreman run merge --id <run-id>                       # squash-merge the approved PR
```

**Unattended-run-control (2026-09).** `run cancel` no longer just marks the
run projection terminal: `Dispatcher.handle_run_terminated/3` now also
requests `RunControl` to kill the dispatched agent — including the
OS-level process, via `RunControl.cancel_agent/1` ->
`Jido.Harness.Run.cancel/1` — for `RunCancelled`, `RunFlaggedStuck`,
`RunFailed`, and `RunDeleted` (not `RunCompleted`/`RunBlocked`, where the
executor has already finished or is halting on its own). `run pause`
interrupts the current phase the same way but commits its partial work to
the run branch first and keeps the run's worktree, slot, and Beads lease
claim releasable-but-resumable rather than terminal. `run resume`
re-enters the run at the first non-`completed` phase, rehydrating the
persisted worktree rather than re-creating it, and re-runs that phase from
scratch against the committed partial state — a resumed phase whose agent
produces no *new* output will fail its `requiredFile` discovery gate
exactly as a first attempt would; that is correct, not a regression to
soften.

**What `run cancel` does to the task (foreman-gxxd4).** The executor stops a cancelled run without a `task.execution_*` command, so nothing settled its task and the row stayed `in_progress` for good. `Dispatcher.handle_run_terminated/3` now passes the event type on: for `RunCancelled` (and only for it, whatever the operator wrote as the reason) `BootReconciliation.run_terminated/3` sends `task.run_terminated` with `outcome: "cancelled"`, and the one `TaskRunTerminated` event that acknowledges the run also moves the task to `failed`. Acknowledgement and settle are one event, so no other command can land between them. The task stays bound to the run (`task.retry` accepts only a task whose bound run it is attested against, in `in_progress` or `failed`) and records it as `acknowledged_run_id`. `CommandGateway.cancel_queued_run/2` (a run still waiting for a slot) and the boot orphan scan (a task whose `RunCancelled` the Dispatcher missed, read from the run's projected `cancelled` status) send the same outcome under the same command id `foreman:task-ack:<task>:<run>`. A task that already acknowledged its run is not revisited, so rows that earlier cancels left `in_progress` are not settled retroactively. A cancelled run that never started has no run projection, so `task.retry` accepts it on the task's own acknowledgement of that run (`CommandGateway`'s retry enrichment); any other task still needs its bound run to be terminal.

**What `run cancel` does to the task's bead (foreman-gxxd5).** Settling the task was not enough for a bead-backed one. The executor also stops without the provider's `fail`, so the bead the run had claimed stayed `in_progress`; the next boot's `BootReconciliation.reconcile/0` reopened it as an orphan (the cancelled run is not an active run), and `BeadsWatcher` read that `open` line, newer than the failure, as the operator's re-open (`check_dedupe/2` → `{:retry_reopened, ...}`, `task.retry`, a new approval, a NEW run). A cancelled task ran again unasked. Now `dispatch_task_run_terminated/4`, the one place that acknowledgement is sent for the live cast, the deferred scan and the boot orphan scan, calls `RunExecutor.fail_cancelled/2` in a process of its own (`Task.start`: the Dispatcher never does provider IO, and this mailbox must not wait on `br`) once the acknowledgement of a `cancelled` outcome is accepted. It runs the provider's `fail` as the keyed effect `effect:task_provider:<run_id>:fail:<issue_id>`, the key a failed phase uses (Beads: `blocked`, transition comment `foreman-run-cancelled:<run_id>`; Kata: reopened and unclaimed, with a comment), and only for a task that is `provider_tracked`, in a project with a task provider, whose run still holds the issue: `Reconcilers.TaskProvider.held?/2` reads the run's own keys (its `claim` completed, its `complete` and `fail` did not), not the provider. So a run cancelled while it waited for a slot (`CommandGateway.cancel_queued_run/2` does not go through this path), or admitted but cancelled before its executor claimed, leaves its issue as it is; a run whose phase had already failed, or whose completion closed the issue, is not handed back twice; and a refused or failed call (`effect_undecided`, a provider error, a lease timeout) is logged as `BootReconciliation failed handing back the issue of task ...` and leaves the issue as the provider has it. Recovery is deliberate: `br update <id> --status=open` re-opens the bead and the watcher retries the task (`docs/user-guide.md` §7.2). A cancel that lands while the executor's claim is still in flight finds nothing held (`:not_held`), so `RunExecutor.continue_kickoff/1` hands the bead back itself once the claim settles: when `RunControl.intent/1` is `:cancel` it calls `fail_cancelled/2` before `run_phases`, under the same effect key (whichever of it and `BootReconciliation` runs second dedupes), and a provider error or exit there is only logged. Known limits: a hand-back that fails (for example a lease-contention timeout) still leaves the bead `in_progress`, the next boot reopens it and `BeadsWatcher` retries the task, the same limit as the boot-path hand-back; and for an `implement-trd-beads` run that holds its epic's whole-run Beads lease, the Dispatcher releases that lease on `RunCancelled` before the hand-back runs, so with another run queued on the same database the `fail` can wait out `BeadsDbLease.with_lease/4`'s 5 s poll budget (`:lease_timeout`) and is then only logged.

### Go CLI Commands

`task create`/`retry`/`get`/`list`/`update` are REMOVED (TRD-018, 2026-09-13) —
their handlers were deleted from `packages/foreman_cli/cmd/foreman/task.go`;
invoking any of them produces the CLI's standard "unknown subcommand" error.
`task approve <task-id>` was re-added on its own (see "Approve a task").
The remaining surface:

```bash
foreman task approve <task-id> [--approved-by <name>]   # operator credential; starts an open task
foreman task close <task-id>                            # operator credential; closes the Foreman row ONLY (bead stays: `br close <id>` still needed)
foreman run submit --auto-approve=false ...             # seat-safe: creates the task without approving it
foreman run list             # List run projections
foreman run get <id>         # Fetch run projection
foreman run cancel --id <id> --reason <text>
foreman run pause --id <id> --reason <text>  # stop now, resumable
foreman run resume --id <id>                  # continue a paused run
foreman run remove --id <id> # Remove run and clean worktree/branch
foreman run reset --id <id>  # Clear failed/stuck run projection
foreman run approve-merge --id <id> --approver <name> --identity <github:login> --head-sha <sha> --acknowledge-gate-off  # open the merge gate for the head you reviewed (gate-off project; on a gated project drop the flag)
foreman run merge --id <id>  # squash-merge the approved PR (pinned to the approved head; a push after approval voids the approval)
foreman project list         # List projects
foreman project get <id>     # Fetch project
foreman project open <id>    # Open /dashboard/projects/<id> in the browser (needs FOREMAN_API_TOKEN; token goes in the URL)

# Workflow install (one-time bootstrap per machine)
foreman workflow install
```

**Installed copies are not compared with the bundled ones.** Dispatch never checks `~/.foreman/workflows/` against `priv/defaults/workflows/`: an old-format copy fails validation at load (`{:missing_phase_action, i}`), but an older, still-valid copy runs silently. After editing bundled workflows or prompts, run `foreman init --force` to refresh the installed copies.

### Workflows

Bundled workflows live in `packages/foreman_server/priv/defaults/workflows/`:

| Workflow | Select via | Description |
| --- | --- | --- |
| `assess` | `--workflow-type assess` | Analyze impact, constraints, and risks before implementation begins. |
| `discover` | `--workflow-type discover` | Scope the request and collect the repository context needed for execution. |
| `fix` | `--workflow-type fix` | Fix an issue via the ensemble fix workflow. |
| `implement` | `--workflow-type implement` | Generate and refine the code changes required for the task. |
| `implement-trd` | `--workflow-type implement-trd` | Implement a TRD using the ensemble skill. |
| `implement-trd-beads` | `--workflow-type implement-trd-beads` | Drive a Beads epic tree to completion with the ensemble `beads-build` skill (`/skill:ensemble-beads-build <epic-bead-id> --foreman`); the run fails unless every descendant of the epic is `closed`. |
| `plan` | `--workflow-type plan` | Run the plan workflow (create-prd → create-trd). |
| `prd` | `--workflow-type prd` | Full ensemble chain: create-prd, refine-prd, create-trd, refine-trd, implement-trd. |
| `release` | `--workflow-type release` | Finalize outputs, publish deliverables, and complete release steps. |
| `review` | `--workflow-type review` | Review the run's work with the CodeRabbit CLI and this repository's rules, then open the pull request. |
| `trd` | `--workflow-type trd` | Create a TRD from a PRD and implement it via the ensemble chain. |
| `verify` | `--workflow-type verify` | Run validation, testing, and quality checks for the completed work. |

---

