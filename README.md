# Foreman

Foreman orchestrates AI-agent workflows backed by the Elixir/Phoenix
service in `packages/foreman_server`. This repository contains:

| Path | Role |
|---|---|
| `packages/foreman_server/` | The Elixir/Phoenix runtime. Hosts the `ForemanServer.AgentRuntime` subsystem (TRD-2026-6af02293, TRD-2026-4212be7e) and the workflow catalog (TRD-2026-96872fc5). |
| `packages/foreman_cli/` | The Go CLI. Wraps the Phoenix HTTP boundary for operator use; the only operator-facing path into the runtime. |
| `packages/jido_harness/` | Vendored Sunstone-Partners fork of `agentjido/jido_harness`. The current agent-execution backend (see `JIDO_FORKS.md` for pinned SHAs). |
| `ops/herdr-sidebar/` | Optional Herdr desktop-app sidebar panel listing runs by project and status, with each project's queue of waiting work, a notification when a run completes, and a live run-detail tab (status line, overview, phase reports, activity, changes, PR evidence, and a merge button for an eligible PR); reads Foreman through the `foreman` CLI and `GET` requests to its HTTP API and changes it only through buttons that ask first (reset a failed run, approve a task that is awaiting approval, merge a PR). See its [`README.md`](./ops/herdr-sidebar/README.md). |
| `docs/PRD/` | Product requirements documents, one per design slice. |
| `docs/TRD/` | Technical requirements documents, one per design slice. |
| `docs/architecture/`, `docs/standards/`, `docs/guides/` | Architectural context, the project constitution, and step-by-step operator/developer guides. |
| `JIDO_FORKS.md` | Pinned Jido fork manifest — single source of truth for which SHA each Jido dependency references in `packages/foreman_server/mix.exs`. |
| `AGENTS.md` | Agent-context contract for coding subagents (read-only here). |
| `CLAUDE.md` | Index of the durable developer architecture conventions; each section links to its full text in `docs/lessons/` (start here when modifying the runtime). |

## Subsystem documentation

| Slice | Doc |
|---|---|
| `foreman_server` agent runtime (TRD-2026-6af02293) | [`CLAUDE.md`](./CLAUDE.md) §1–§10 (developer conventions, full text in [`docs/lessons/agent-runtime-conventions.md`](./docs/lessons/agent-runtime-conventions.md)), [`docs/user-guide.md`](./docs/user-guide.md) (operator config & adapter extension). |
| Jido migration (TRD-2026-4212be7e) | `JIDO_FORKS.md` (fork inventory), `docs/guides/adding-a-jido-harness-provider.md` (provider extension), and per-PR notes in `docs/TRD/`. |
| Claude Projects (epics E0-E16) | [`docs/guides/testing-claude-projects.md`](./docs/guides/testing-claude-projects.md) (what to try, in what order, known issues), [`docs/acceptance/README.md`](./docs/acceptance/README.md) (live evidence). |
| Go/Elixir CQRS parity (TRD-2026-96872fc5) | per-PR notes in `docs/TRD/`; the `Workflow.Catalog` GenServer (CLAUDE.md §11, [`docs/lessons/workflow-catalog-and-worktree-contract.md`](./docs/lessons/workflow-catalog-and-worktree-contract.md)) owns every manifest and prompt at runtime, hot-reloads on a 2 s poll, and auto-installs bundled templates when `~/.foreman/workflows` (or the `config :foreman_server, :workflow_root` override) has no `*.yaml`. |

## Projects workflow

A project is a registered repository with standing instructions, durable memory, a read-only library, a coordinator you can chat with, and a set of threads (agent work, each with its own branch and PR). What ships on `main`:

- **Standing context** — goal and instructions, memory (`.foreman/memory/`) and library (`.foreman/library/`) reach every agent launch on both doors through `ProjectContext.build/2`; environment, secrets, setup script and network policy are per-project records.
- **Threads and steering** — list, stop, resolve and steer threads; steering is delivered into the running session for claude and pi, with pause, commit, resume with your message as the fallback.
- **Overview and workspace** — "what needs me?" grouping at `GET /api/projects/:id/overview` and the LiveView workspace at `/dashboard/projects/:id` (bearer-token guarded): a sidebar of threads, the coordinator chat, and one thread's conversation and controls at `/dashboard/projects/:id/threads/:thread_id`.
- **Coordinator** — one durable conversation per project that answers, asks, proposes and starts threads through a closed command set; it can never merge or approve.
- **Approvals and questions** — agent tool-permission requests and operator questions surface as "waiting on you"; decide them with the CLI, `POST /api/commands` or the workspace (Approve / Deny in the open thread's pane, a "Questions for you" pane with an answer box); there is no MCP tool to decide them. An answer must fit the steering message the agent receives (8000 characters minus a per-question prefix, `{:answer_too_long, length, max}` / HTTP 422 beyond it). pi has no per-tool permission prompts, so it never raises an approval.
- **Approvals and questions: reads and scope** — list them with `foreman approvals|questions list`, `GET /api/projects/:id/approvals|questions`, `GET /api/runs/:run_id/approvals` or the read-only MCP tools `foreman_approvals_list` / `foreman_questions_list` (one typed payload for HTTP and MCP). Approving decides ONE request; only an in-flight approval (a Claude phase in `approval_mode: prompt`) is per call, while a post-hoc approval (`resume_with_override`) relaxes the approval mode of the run's next phase as a whole, so every tool of that phase is allowed.
- **PR watching and auto-fix** — observation by default, bounded opt-in fix threads; verified against a real private GitHub repo (the workspace buttons and the `pr_auto_fix` policy off/on/bounded included) and, in a temporary public window of a scratch repository, an operator merge under real branch protection (a required review and required status checks; the squash results had one parent, but a refusal by `required_linear_history` itself was not tested); the voiding of an approval by a later push (#650) is covered by tests and not re-run live (see `docs/acceptance/github-live-run.md`, `docs/acceptance/live-github-protection-ui-autofix.md` and `docs/acceptance/live-github-branch-protection.md`).
- **Notifications, schedules, usage and limits, pause/resume, adoption and setup recommendations.**
- **The merge gate is operator-only** (`foreman run approve-merge --head-sha <sha>`, then `foreman run merge`). You approve the exact commit you reviewed; a push after approval voids the approval and holds the gate again. A project can also require evidence for that commit: with the `required_checks` setting on (`foreman project update --required-checks '<json>'`, operator-only, off by default), `approve-merge` is refused unless the required checks, a review-findings record and a risk record for that head are eligible, with a recorded risk level of `LOW` or `MEDIUM` (`HIGH`, or a level the server does not recognise, refuses), or an operator waived the waivable reasons (`foreman run waive-evidence`; a `HIGH` level is the reason `risk_high`, which can be waived with a recorded reason, and an unrecognised level is never waivable); the agent's findings and the risk rationale are shown, never a substitute for your review. What it does not enforce, and the known gaps, are in the [user guide](./docs/user-guide.md#pr-watching-and-auto-fix) and the [Phase 1 exit record](./docs/decisions/phase-1-trustworthy-pr-delivery-exit.md).
  A project without `required_checks` has its gate off and no evidence is checked, so there `approve-merge` is refused unless you add `--acknowledge-gate-off`; the acknowledgement is recorded in the approval event (`gate_off_acknowledged`).
- **Acceptance evidence** — verdicts for the Claude Projects capabilities C1-C13 and the residual gaps are in [`docs/acceptance/parity-audit.md`](docs/acceptance/parity-audit.md) (earlier narrative audit: [`docs/audit/claude-projects-parity-audit.md`](docs/audit/claude-projects-parity-audit.md)); how to run the live acceptance and the evidence index are in [`docs/acceptance/README.md`](docs/acceptance/README.md).

Quickstart (server running via `devbox run server`; `FOREMAN_API_URL` defaults to `http://127.0.0.1:4766`, set `FOREMAN_API_TOKEN` for the CLI):

```bash
foreman project create --id demo --path /srv/demo \
  --task-provider beads --task-provider-database-path /srv/demo/.beads
# A Kata-backed project instead binds --path (absolute) as the kata working directory:
#   foreman project create --id demo-kata --path /srv/demo-kata --task-provider kata
foreman project update --goal "Ship the importer" --instructions-file ./INSTRUCTIONS.md demo
foreman project memory write --name conventions --file notes.md demo
foreman project chat demo "triage the failing nightly build"
foreman thread list --project demo
foreman run approve-merge --id <run-id> --approver me --identity github:<login> --head-sha <sha> --acknowledge-gate-off  # gate-off project (no required_checks); on a gated project drop the flag
foreman run merge --id <run-id>
```

The Overview has no CLI verb that prints it; `foreman project open demo` opens the workspace that shows it in your browser (needs `FOREMAN_API_TOKEN`; the token goes in the opened URL, so it lands in the browser's history). By hand: open `/dashboard/projects/demo?token=<FOREMAN_API_TOKEN>`, or read `GET /api/projects/demo/overview`. Full walk-through: the "Projects workflow" chapter of [`docs/user-guide.md`](./docs/user-guide.md); where each capability lives: [`docs/lessons/claude-projects-architecture.md`](./docs/lessons/claude-projects-architecture.md).

Accessibility of the workspace, settings and run-dashboard pages is checked by a local browser script (axe-core, keyboard order, idle WebSocket frames): `scripts/e2e/ui-a11y/`, see [`docs/spikes/E16-SP1.md`](./docs/spikes/E16-SP1.md).

## Threads

A thread is the operator-facing unit of work (a workflow run, `run:<id>`, or a jobsite, `jobsite:<id>`) with its own branch/PR. Surfaces:

- HTTP: `GET /api/projects/:project_id/threads`, `GET /api/threads/:id`, `GET /api/threads/:id/transcript`, `GET /api/threads/:id/stream` (SSE), `POST /api/threads/:id/stop`, `POST /api/threads/:id/steer`, `POST /api/threads/:id/rereview` (re-run an `undetermined` review), and the deterministic lookup `GET /api/projects/:project_id/threads/find?q=&external_id=&branch=&pr=`.
- MCP: `foreman_thread_list`, `foreman_thread_get`, `foreman_thread_transcript`, `foreman_thread_find` (read) and the write-gated `foreman_thread_stop`, `foreman_thread_steer`.
- CLI: `foreman thread list|get|stop|steer|resolve|reopen|rereview`.
- Overview: `GET /api/projects/:project_id/overview` groups a project's newest 500 threads (ready for review / waiting on you / working / landing / idle / resolved) with counts, an attention flag, a `truncated` flag and tab data; MCP `foreman_overview` (read-only); `attention` on project payloads. Merging stays operator-only.
- Commands/events: `thread.resolve` / `thread.reopen` (`ThreadResolved` / `ThreadReopened`) and `run.steer` (`RunSteerQueued`, then the system-only `run.steer.deliver|consume|undeliver` -> `RunSteerDelivered|Consumed|Undelivered`; deliberately not operator-allowlisted).
- Config: `config :foreman_server, :threads, idle_resolver:, idle_resolve_after_days:, sweep_interval_ms:` (idle auto-resolve of terminal, PR-less threads).

Steering: a steer to a running claude/pi phase is written into the live agent session (taken after its in-flight tool call, no pause; delivery states `RunSteerDelivered` / `RunSteerConsumed` / `RunSteerUndelivered` show in the transcript). Every other case falls back to `"pause_resume"` (the thread DTO's `steering` field): pause, commit partial work, resume with the operator message in the next phase prompt (jobsite door: `POST /api/jobsites/:id/resume` with a `prompt`, i.e. `Jobsite.steer/3`). Transcripts are bounded: `omitted_entries`/`truncated` flag dropped `run_logs`, and jobsite turns carry no timestamps or operator turns. Details: [`docs/user-guide.md`](./docs/user-guide.md), [`docs/cli-reference.md`](./docs/cli-reference.md).

## Operator run dashboard

The Phoenix server exposes two bearer-token guarded browser dashboards:
`/dashboard` keeps the existing Jido live dashboard, and `/dashboard/runs`
opens the operator run-management dashboard. `/dashboard/runs` reads run,
phase, task, durable log, worktree, and PR projections; Stop maps to
`run.pause` with reason `operator_pause`, Resume to `run.resume`, Reset to
`run.reset`, and Abandon to `run.remove`. See `docs/user-guide.md` for the
operator workflow and action semantics.

The full operator command allowlist — including `project.reactivate`,
`task.update`, and `inbox.send`, which have no other narrative home in this
repo's docs — is enumerated in `docs/user-guide.md`'s HTTP API section
(`ForemanServer.CommandGateway.@allowed_operator_types`).

## Beads sync (atomic task.create + bidirectional sync)

The Go/Elixir CQRS slice wires Beads (the `br` CLI) into Foreman so
that projects with a configured `:create` task provider get
atomic `task.create` (mint Bead + emit `TaskCreated` together) and,
with the watcher enabled, inbound Beads appear as Foreman tasks.

- **Atomic `task.create` (provider-backed projects).** For projects
  with a configured `:create` provider, `POST /api/commands` with
  `task.create` runs the four-stage actor pipeline; the MCP
`foreman_task_create` helper requires `description` for `FOREMAN_TASK_DESCRIPTION`,
passes `prompt` separately for `:prompt`-action phases, and defaults
`auto_approve: true`. The aggregate
  emits a stage-1 `TaskCreated` event spec, the actor calls
  `provider.create/2` to mint a Bead, the actor re-decides with the
  Bead ID as `payload.external_id`, and `CommandRouter` appends the
  committed event. The Bead ID is surfaced in the HTTP response.
  `foreman task create` is REMOVED (TRD-018, 2026-09-13) — that CLI
  verb no longer prints it to stdout, but the linkage is unchanged:
  task creation is now driven by Beads (`br create`, or transitioning
  an existing bead to `status: open`), BeadsWatcher dispatches the
  internal `task.create` command, and the Bead ID still lands as
  `external_id` on the persisted event — read it via
  `GET /api/tasks/:id`. Projects without a `:create` provider take
  the no-op path: no Bead is minted, no `external_id` is surfaced,
  and the `task.create` response carries only the Foreman `task_id`.
- **Task-provider config (provider-conditional).** The project's binding to
  its tracker follows the provider's declared `storage_scheme`. Beads
  (`sqlite`) needs an absolute `task_provider.config.database_path`; the Go CLI
  requires `--task-provider-database-path` only when `--task-provider=beads`.
  Kata (`cli_process`) needs an absolute `task_provider.config.cwd`; the Go CLI
  sends the absolute `--path` as `config.cwd` and rejects
  `--task-provider-database-path` for Kata. See "Kata task provider" below.
- **Beads → Foreman (inbound).** Opt in with
  `config :foreman_server, :start_beads_watcher?, true`. The
  `BeadsWatcherSupervisor` spawns one `BeadsWatcher` per registered
  project; each watcher tails the project's JSONL and dispatches
  `task.create` for new Beads that Foreman doesn't yet own. Dispatch is
  opt-IN by label: only Beads tagged `foreman-exec`
  (`br update <id> --add-label foreman-exec`) route to Foreman; untagged
  Beads are skipped for external processing. A tagged, open Bead also needs
  an `issue_type` that some workflow manifest maps in `task_types:`; one that
  none maps is held untouched (outcome `:unmapped`) and re-checked every poll,
  and `foreman doctor`'s `workflows.bead_types` row lists which types dispatch
  and which are held. See `docs/user-guide.md`
  and `docs/lessons/beads-runtime-and-dispatch.md` ("Beads Dispatch Partitioning via Label Gate").
- **Orphan janitor.** Opt in with
  `config :foreman_server, :start_beads_orphan_janitor?, true`. After a
  grace window, `BeadsOrphanJanitor` closes Beads whose matching
  Foreman task never landed (stranded issuance) or whose Foreman task
  already terminated. Review gap beads that have not been dispatched yet
  (no task) are never closed as orphans. The janitor caches its last scan counters as
  `orphan_backlog` (8 fields: `lines_processed`, `lines_tagged`,
  `lines_untagged`, `lines_malformed`, `lines_retained`,
  `lines_closed`, `lines_age_young`, `lines_no_linked_at`).
  `ForemanServer.CLI.DoctorTaskProvider` reads this snapshot via the
  supervisor's CQRS read boundary — it never triggers a scan itself,
  and `orphan_backlog` is `nil` until the first scan completes for a
  registered project. See §10 in `docs/user-guide.md` for how to
  invoke it today.
- **Operator remediation.** `foreman task retry` is REMOVED (TRD-018,
  2026-09-13) — the CLI verb is gone, though the internal
  `task.retry` command it issued still exists (only a task whose bound
  run is already terminal is eligible) and is sent on `POST /api/commands`.
  Re-opening the bead (`br update <id> --status=open`) after a failed run is the
  recovery: the watcher retries the task (`task.retry`) and re-approves it under a
  fresh approval id scoped by its retry count, so exactly one NEW run starts and the
  failed run's history is kept. It only acts on a `failed` task whose bead line is
  newer than the failure (never on an active or finished run, and never in a loop
  for a bead that fails instantly). An explicit `task.retry` on `POST /api/commands`
  works too; see `docs/user-guide.md` §7.2 ("Recovering from a preflight failure").

Enablement, the per-project `task_provider` block, the doctor health
check, and the orphan janitor's opt-in semantics are documented in
[`docs/user-guide.md`](./docs/user-guide.md) §10. Note: the doctor
check (`ForemanServer.CLI.DoctorTaskProvider`) is not yet wired to the
Go CLI — `foreman doctor task_provider` does not run today; see §10
for the current invocation path. See
[`docs/cli-reference.md`](./docs/cli-reference.md) for the CLI surface
and [`CLAUDE.md`](./CLAUDE.md) §11–§13 (full text in
[`docs/lessons/workflow-catalog-and-worktree-contract.md`](./docs/lessons/workflow-catalog-and-worktree-contract.md) and
[`docs/lessons/durable-execution-and-dashboard.md`](./docs/lessons/durable-execution-and-dashboard.md)) for the architectural
invariants.

## Kata task provider

Foreman can use [Kata](https://katatracker.com) (`kata`, tested against
v0.23.0) instead of Beads as a project's task tracker (provider id `kata`,
contract version `kata.capabilities.v1`). Setup:

```bash
brew install kata                                  # macOS
curl -fsSL https://katatracker.com/install.sh | bash   # Linux
cd /srv/demo-kata && kata init                      # binds the workspace (.kata.toml)
foreman project create --id demo-kata --path /srv/demo-kata --task-provider kata
```

`--path` must be absolute; it becomes `task_provider.config.cwd`, the
directory every `kata` command runs in. `--task-provider-database-path` is
rejected for Kata. Switch an existing project with
`foreman project update --task-provider kata <id>` (the CLI reads the
project's registered path and sends it as `config.cwd`). Kata, not Foreman, is
authoritative for claim state, and Foreman does not scan Kata for orphans: a
stranded claim is released by an operator with `kata unassign <ref>`. The Kata
health report (`ForemanServer.CLI.DoctorTaskProvider`, same not-yet-wired
caveat as above) and the operator semantics are in
[`docs/user-guide.md`](./docs/user-guide.md) §10.

## Per-DB Beads lease (Beads write serialization)

SQLite's single-writer protocol cannot tolerate concurrent `br`/`bv`
writers or writers running alongside `bv --robot-plan`. The
`ForemanServer.Aggregates.BeadsDbLease` aggregate is an event-sourced
lock keyed by the configured absolute Beads DB path passed at acquire
time, giving process-local serialization through the Actor mailbox
while surviving Foreman restarts via persisted events. Different DBs
and direct (`foreman run`) workflows remain parallel. Callers must
pass the same absolute path on every dispatch — symlink aliasing
(e.g. `/tmp/...` vs `/private/tmp/...`) is NOT collapsed and will
register separate lease streams.

- `lease.acquire` is atomic — if the DB is free, the run becomes the
  holder; if held, the run is enqueued as a waiter and admission
  returns `:queued`.
- `lease.release` and `lease.remove_waiter` are dispatched at every
  terminal run event (`RunCancelled`, `RunDeleted`, `RunFlaggedStuck`,
  `RunCompleted`, `RunFailed`, `RunBlocked`).
- When the holder releases with waiters, the aggregate emits a single
  `BeadsDbLeaseTransferred` event that releases the old holder and
  promotes the head waiter atomically.
- A hold taken for one `br` call (`BeadsDbLease.with_lease/4`: `BeadsAdapter`,
  each `BeadsWatcher` read pass) carries the server's
  `ForemanServer.Incarnation`. A server killed mid-call strands that hold in
  the event store; the next server takes it over at once (and boot
  reconciliation releases it) instead of queueing behind it, so
  `BeadsWatcher` keeps importing after a restart. Holds without an
  incarnation (`RunAdmission`'s whole-run hold) are reclaimed through run
  liveness only.
- A `with_lease/4` caller killed inside a live server (`Process.exit(pid, :kill)`,
  a supervisor's `:shutdown`, a linked crash) never runs its `after`, and the
  incarnation tag cannot call its hold dead because its server is alive. Each
  call is watched by a `BeadsDbLease.Keeper` that, when the caller goes down,
  releases its hold (`lease.release`) and drops its queue entry
  (`lease.remove_waiter`), so a dead holder frees the lease and a dead waiter
  is never promoted. There is no TTL: a long `br` call keeps its lease for as
  long as its caller lives.
- `RunAdmission.start/3` fail-closed: any uncertainty around the lease
  decision returns `{:error, ...}` and skips dispatch; a `:queued`
  decision returns without starting the supervisor and the dispatcher
  picks the run up again on `BeadsDbLeaseTransferred`.
- **Scope limitation — operator responsibility outside Foreman.** The
  lease serializes only admission through Foreman. External `br`
  writers and `bv --robot-plan` invocations launched outside Foreman
  (e.g. from a human shell or an unrelated automation) are NOT gated
  by this lease — if you bypass Foreman and write to the same Beads DB
  concurrently with a held lease, SQLite's single-writer model will
  still see concurrent writers. Operators must observe single-writer
  discipline themselves; this lease exists to prevent two
  Foreman-dispatched runs from racing on the same DB, not to mediate
  file-system access against unrelated processes.

See [`CLAUDE.md`](./CLAUDE.md) §15 (full text in [`docs/lessons/beads-sync-and-lease.md`](./docs/lessons/beads-sync-and-lease.md)) for the architectural invariants.

## Task-provider boundary overview

The Go/Elixir CQRS task-provider slice keeps task-tracker ownership on
the tracker side (Beads or Kata, chosen per project by the `task_provider`
block) and splits Foreman's responsibilities by lifecycle:

- `RunExecutor` drives claim, complete, and fail transitions during an
  active run.
- `Workflow.BootReconciliation` drives orphan-reopen on boot.
- `ForemanServer.CLI.DoctorTaskProvider` is the health check; it is not
  yet exposed as a Go CLI subcommand (see §10 below for how to invoke
  it today).

Enablement, the per-project `task_provider` block, and doctor output are
documented in [`docs/user-guide.md`](./docs/user-guide.md) §10.

Observability is split by destination: Langfuse remains the LLM trace target
for existing OTel spans (the collector always fans them out to Lens; the
`LITELLM_TRACING_KEY` only authorises that exporter, without it Lens answers 401 and only Lens delivery is affected), while SigNoz operational logs are opt-in via
`FOREMAN_SIGNOZ_LOGS_ENABLED=true` plus `FOREMAN_SIGNOZ_OTLP_ENDPOINT` for an
OTLP logs endpoint, `FOREMAN_SIGNOZ_OTLP_HEADERS` for optional collector
credentials (comma-separated `key=value` pairs), and `FOREMAN_SIGNOZ_LOG_LEVEL`
for the minimum exported severity (default `info`), parsed once into
`config :foreman_server, :signoz_logs`. See
[`docs/user-guide.md`](./docs/user-guide.md#8-telemetry-otel-litellm-and-langfuse).

Workflow phases support `commit:` to defer phase commits, `stack_pr:` to
request a phase PR record from the single Foreman run branch to the recorded run
base branch, and `timeout_minutes:` (alias `timeoutMinutes:`) to declare a non-negative-integer execution
timeout in minutes — `0`, or an omitted key, both mean no timeout (the
default). Declare a positive value to opt a phase back into a deadline.
The default run branch is `foreman/<task-id>/<run-id>` — `<task-id>` is
the provider-facing identifier when available (falls back to `<run-id>` for ad-hoc),
so each retry of the same task gets a unique branch. `stack_pr:` reuses the existing head/base PR when present, pushes before reuse so provider diffs stay current, records
no-op when there are no committed diffs, and suppresses final AutoPR only for
created/reused phase PR records. For task-backed runs, final AutoPR uses the task title as
the PR title and the task description as the PR body, unless the project sets
`pr_body_headings`: then the body carries those headings, filled from the task, the
run's commits and the phase artifact. Ad-hoc no-task runs keep the legacy
generated run/artifact body. Full operator semantics live in
[`docs/user-guide.md`](./docs/user-guide.md#pr-creation-and-merge-reconciliation).

## Agent runtime (Jido-harness backed)

The agent runtime is an OTP-supervised, backend-agnostic façade over
pluggable adapters. Callers register a module that implements
`ForemanServer.AgentRuntime.BackendAdapter`, then call
`ForemanServer.AgentRuntime.execute/3` to run prompts.

The current default adapter is
`ForemanServer.AgentRuntime.Adapters.JidoHarnessAdapter` (TRD-2026-4212be7e
JHA-T002 / JCR-T001), which delegates to the vendored
`Jido.Harness` package under `packages/jido_harness/`. Adapters for
`:pi` and `:claude` ship through Jido Harness (`:litellm` is a model
dispatcher reached through one of them, not a provider). Readiness is
checked on every `execute/3` call, and workflow-phase `models.default`
values are forwarded to the selected provider as the run model (see
`CLAUDE.md` §1–§9, full text in `docs/lessons/agent-runtime-conventions.md`).
Every `:pi` phase worker is launched with `PI_SUBAGENT_CHILD=1`, so a pi
extension installed machine-wide cannot replace that model; the marker does
not silence the extension's advisor gates (see
[`docs/user-guide.md`](./docs/user-guide.md) §7.3).

```elixir
defmodule MyApp.ClaudeAdapter do
  use ForemanServer.AgentRuntime.BackendAdapter

  def name, do: :claude
  def capabilities do
    %{
      type: :remote,
      strengths: [:long_context, :code_review],
      weaknesses: [:image_input],
      supported_contexts: [:code_review, :brainstorm],
      cost_per_call: 0.012,
      typical_latency_ms: 4_500
    }
  end

  def available?, do: true

  def execute(%{prompt: prompt, context: ctx}, _opts) do
    MyApp.ClaudeAPI.complete(prompt, ctx)
  end
end

# Register via config (preferred)
config :foreman_server, :agent_runtime,
  enabled: true,
  adapters: [ForemanServer.AgentRuntime.Adapters.JidoHarnessAdapter]

# Call it:
ForemanServer.AgentRuntime.execute("Summarize this PR", %{pr: 123},
  strategy: :automatic, task_type: :code_review)
```

See [`docs/guides/adding-a-jido-harness-provider.md`](./docs/guides/adding-a-jido-harness-provider.md)
for the operator-facing provider extension flow, and
[`docs/user-guide.md`](./docs/user-guide.md) §7 for the agent runtime
and adapter overview.

## Agent command assets

The Go CLI includes `foreman commands` for generating Foreman shortcuts for AI-agent tools. It emits Claude Code project-local slash-command Markdown and Pi skills (project installs go to `.pi/skills/`; global ones to `~/.pi/agent/skills/`) and OMP skills (`.pi/agent/skills/`). Codex and OpenCode remain generate-only copyable assets.

```bash
cd packages/foreman_cli
go run ./cmd/foreman commands inventory
go run ./cmd/foreman commands generate --agent all --output ./foreman-agent-commands
go run ./cmd/foreman commands install --agent claude --scope project
go run ./cmd/foreman commands validate
```

Generated assets call the real `foreman` CLI and inherit `FOREMAN_API_URL` / `FOREMAN_API_TOKEN` from the shell that runs them; they do not embed credentials. An agent Foreman launches (a workflow phase, a coordinator, a review evaluator) does not inherit the server's own credentials: `FOREMAN_API_OPERATOR_TOKEN`, `FOREMAN_API_TOKEN`, `FOREMAN_API_SEAT_TOKEN` and `SECRET_KEY_BASE` are unset in its environment, so an asset run by such an agent needs a credential handed to it explicitly. See [`docs/user-guide.md`](./docs/user-guide.md) and [`docs/cli-reference.md`](./docs/cli-reference.md) for support states and exact flags.

## API authentication

The Foreman JSON API (`/api/*`) **fails closed**: with no `FOREMAN_API_OPERATOR_TOKEN` configured every request gets `401 Unauthorized`, in every environment. Dev needs the token too: `config/dev.exs` sets `allow_insecure_local: false` for `/api` and `/mcp`, so export `FOREMAN_API_OPERATOR_TOKEN` in the shell that runs the server and `FOREMAN_API_TOKEN` in the shell that runs the CLI. Only the test environment opts in (`config :foreman_server, :api, allow_insecure_local: true`), and an operator can opt in on a trusted local node with `FOREMAN_API_ALLOW_INSECURE_LOCAL=true` (only the exact value `true`; never weakens a configured token). The other surfaces fail closed without a token too: `/api/jobsites` and `/dashboard*` (no opt-in), and MCP (unless `allow_insecure_local: true` in the MCP config, and never when a token is configured). Upgrading from a build where `/api` was open: set `FOREMAN_API_OPERATOR_TOKEN` on the server and `FOREMAN_API_TOKEN` on every client (the Go CLI sends it when set), or set the opt-in for a trusted local server.

Set the `FOREMAN_API_OPERATOR_TOKEN` environment variable on the server to authenticate callers of `/api/*`:

```
FOREMAN_API_OPERATOR_TOKEN=your-secret-token
```

When set, all `/api/*` requests must present the token, normally as an `Authorization: Bearer <token>` header. A matching `?token=<token>` query parameter is also accepted for narrow tooling only, since it ends up in URLs and server/proxy logs. Requests without a valid token receive a `401 Unauthorized` response. Always set it before exposing a server beyond localhost.

`FOREMAN_API_OPERATOR_TOKEN` is the **operator** credential (full access, including `merge_approve`, `run.pr.merge`, `run.pr.waive_evidence`). The CLI and the agents that call it keep using `FOREMAN_API_TOKEN`, so export the same value under that name for them. An optional second token, `FOREMAN_API_SEAT_TOKEN`, is a restricted **seat** credential for agents: it may `GET` any `/api` route and `POST /api/commands` for `task.create`, `run.cancel`, `run.pr.fix_ci`, `run.pr.address_comments` and `run.pr.resolve_conflicts` only; everything else answers `403 {"error":"role_forbidden",...}`. A seat's `task.create` must not ask for `auto_approve` (the approval is operator-only), so a seat submits with `foreman run submit --auto-approve=false ...` and an operator then starts the task with `foreman task approve <task-id>`. It must differ from the operator token (an equal pair refuses to boot, and so does a seat token with no operator token while `FOREMAN_API_ALLOW_INSECURE_LOCAL` is on) and is not accepted on `/mcp` or `/dashboard` (nor as `?token=`: the seat token works only in the `Authorization` header). The agent's CLI just sets `FOREMAN_API_TOKEN` to the seat token. See [`docs/user-guide.md`](./docs/user-guide.md) "Authentication".

The MCP task tools expose `foreman_task_list`, `foreman_task_get`, and write-gated `foreman_task_update` / `foreman_task_add_comment`. Task list supports `project_id`/canonical `status` filters plus `limit`/`offset` pagination and returns `{tasks, total, limit, offset, next_offset}`.

The MCP `foreman_task_create` write tool accepts optional `task_type` and defaults it to `"task"` when omitted.
The MCP `foreman_inbox_send` write tool appends concise run progress notes to the per-run operator inbox when `allow_workflow_writes: true`; it requires `run_id` and a 1-2,000 character `body`, accepts optional `message_id`/`command_id` plus safe metadata, and is default-hidden/refused like other write tools. The MCP `foreman_task_add_comment` write tool appends structured Work Log comments to the provider-backed task for a run; it accepts `run_id`, `workflow_name`, `phase_name`, and `description`, while Foreman resolves the provider issue server-side. Use these for phase starts, material milestones, blockers, and phase completion; bundled prompt phases carry this guidance in prompt text, and the built-in `prd`/`fix` command phases receive the same non-blocking guidance through the worker `system_prompt` sidecar without changing their slash-command prompt. Use `foreman_inbox_get` to read the inbox and `foreman_run_get_logs` / `foreman_run_get_activity` for raw stdout/stderr and heartbeat evidence.

Project memory (`<project>/.foreman/memory/`, `MEMORY.md` index plus topic files; redacted, size-capped, audited by `ProjectMemoryWritten`/`ProjectMemoryForgotten` events) is exposed through the MCP tools `foreman_project_memory_list` / `foreman_project_memory_read` and the write-gated `foreman_project_memory_write` / `foreman_project_memory_forget`, the HTTP endpoints `/api/projects/:id/memory[/:name|/sync]`, and `foreman project memory list|read|write|forget|sync`. See the user guide section "Project memory".

Project repositories (E12): the project `path` is the primary repository (`main`); extra checkouts are attached with `foreman project repo add|remove|list` (operator commands `project.repo.add|remove`, `GET /api/projects/:id/repositories`, read-only MCP `foreman_project_repo_list`). Runs still use one repository until multi-repo runs are enabled. See the user guide section "Repositories".
The project library (`<project>/.foreman/library/`, the only gitignored path under `.foreman/`; read-only files and folders for agents, audited by `ProjectLibraryAdded`/`Replaced`/`Removed` events) is exposed through the read-only MCP tools `foreman_project_library_list` / `foreman_project_library_read`, the HTTP endpoints `/api/projects/:id/library[/:entry_id[/files/*path]]`, and `foreman project library list|add|replace|remove`. Agents see `FOREMAN_LIBRARY_PATH` (a read-only `/library` mount for docker jobsites) and the library index in their standing context. See the user guide section "Project library".

Standing context: every agent launch (workflow phases and jobsite iterations) receives the project instructions, repository list and memory index as its system prompt, built by `ForemanServer.ProjectContext.build/2` with a byte budget and visible truncation markers. Inspect it with `foreman project context <project-id>` / `GET /api/projects/:id/context`. See the user guide section "Standing context".

`foreman_run_status` returns a bounded run-status DTO from run and phase projections: `run_id`, `status`, `terminal`, `project_id`, `task_id`, `workflow_name`, `current_phase`, timestamps, `failure_reason`, `reason` (the admission refusal that deferred a pending run, else `null`) and `recovery` (the latest recovery record of a restarted or reconciled run). `current_phase` adds `input_artifacts`, `context` (what standing context the launch delivered), `execution_profile` (what the backend enforces, including the skill verdict) and `prior_worktree_discarded`. A run that is still waiting for a slot, or deferred by an admission refusal, has no run projection yet: it answers `status` `queued` (or `deferred`, with the refusal in `reason`) instead of NOT_FOUND.

Durable execution (Phase 0): a server restart resumes in-flight runs without resetting their recovery budget, and an external effect (a branch push, a PR create, a task-provider claim/complete/fail/reopen) that a crash left undecided is reconciled at boot or blocks the run (`effect_already_done`, `effect_outcome_ambiguous`, `effect_class_unregistered`) instead of being repeated blindly. The key store is durable only with `config :foreman_server, :jido_ecto, enabled: true` and `JIDO_CHECKPOINT_DATABASE_URL` (the `FOREMAN_JIDO_ECTO_ENABLED` env var named in older docs and comments is not wired); otherwise effects still run but their keys do not survive a restart, and boot and `foreman doctor` (the store line of its `effect_keys` check) say so. At kickoff a run is refused (before the task claim) when its project has a non-default network policy (the host cannot enforce one), when a provider/model is unavailable, or when a `command:` phase names a skill pi provably cannot find. `foreman_queue_status` / `GET /api/queue?project_id=<id>` list a project's `orphan_recovery`, and `foreman doctor` prints the `effect_keys` check (listing unresolved keys never affects `--strict`; only an unreadable store warns). Details: [`CLAUDE.md`](./CLAUDE.md) §13.2 and [`docs/user-guide.md`](./docs/user-guide.md).

`foreman_run_get_logs` reads the Elixir projection of durable worker stdout/stderr events. Known runs with no captured output return an empty result and unknown runs return `NOT_FOUND`, so "wrote nothing" is never confused with "no such run". The read is bounded (latest 500 of at most 5,000 entries / 1 MiB retained per run) and reports eviction as `truncated: true` with non-zero `omitted_entries`.

## Build & test

The Elixir runtime (verified tests in this slice):
```
cd packages/foreman_server && mix test
```

The Go CLI:
```
cd packages/foreman_cli && go build ./...
```

The vendored Jido Harness fork:
```
cd packages/jido_harness && mix test
```

For per-package build/test commands (CLI/daemon/MCP), see each
package's `package.json`/`mix.exs`.
## Verification and development

This project includes tools for validating the README accuracy, running end-to-end smoke tests, and managing Jido upstream upgrades:

**README accuracy validator:**
```bash
bash scripts/test-readme-accuracy
```
Validates that README.md references match the actual repository structure: no legacy paths, existing packages/docs, referenced files, no duplicate headings, correct TRD identifiers, and proper module references. This script ensures the README stays synchronized with the codebase.

**End-to-end task-approval smoke test:**
```bash
bash scripts/e2e-task-approval
```
Exercises the full project → task → run → worker → projection loop through the Go CLI and Phoenix API, validating atomic task creation, approval, and run dispatch. Needs `FOREMAN_API_TOKEN` (the server's operator token) in the shell — the server reads the same value from `FOREMAN_API_OPERATOR_TOKEN`: dev requires a token, and the script refuses to run unauthenticated against a server that wants one.

**Jido upstream upgrade workflow:**

The [`.github/workflows/jido-upstream-upgrade.yml`](./.github/workflows/jido-upstream-upgrade.yml) CI job runs automatically when upstream Jido releases are detected. It evaluates whether Foreman's test suite passes against new Jido commits and adopts the upgrade only when tests are green.

To manually trigger the upgrade evaluation:
```bash
bash scripts/trigger-jido-upgrade.sh
```

The evaluation logic itself lives in [`scripts/ci/jido-upgrade-evaluation.sh`](./scripts/ci/jido-upgrade-evaluation.sh) (JRM-T004): it runs the full Foreman test suite against the candidate Jido version and reports pass/fail. See [`JIDO_FORKS.md`](./JIDO_FORKS.md) for the pinned fork manifest and [`docs/user-guide.md`](./docs/user-guide.md) §7 for runtime configuration.

## Phase stall detection

Foreman supports opt-in phase stall detection through workflow phase `stall_detection` metadata. Valid values are `agent`, `agent_no_output`, `messaging`, `messaging_no_progress`, or a map with `kind`, optional positive `threshold_ms`, and optional `policy` (`fail` or `attention`). Defaults are 900000 ms for agent no-output stalls and 1800000 ms for messaging no-progress stalls. Disable the detector with `config :foreman_server, :stall_detection_enabled, false`; non-positive thresholds are malformed, not a disable shortcut.

Stalls are persisted as `RunStallReported` events via `run.report_stall`, projected to `latest_stall` on run/phase/task projections, and rendered by HTTP/MCP/CLI JSON surfaces that read those projections. Worker heartbeats keep liveness checks alive but do not count as agent output progress.

## Outbound messaging delivery

Run failures, stalls, blocked or stuck runs, approvals/questions, CI failures, PRs ready for review and review verdicts are sent to the configured provider (Telegram, Slack or a generic signed webhook) by `ForemanServer.Notifier`, filtered per project by the `notification_preference` setting (`every_turn` | `blocked_only` | `off`); see docs/user-guide.md. The foundation:

Foreman has opt-in outbound messaging foundation for Telegram bot, Slack incoming-webhook and generic webhook notifications. `ForemanServer.Messaging.notify/2` is non-blocking: it validates provider-neutral attrs and persists enqueue/suppression state only. `ForemanServer.Messaging.Dispatcher` starts after `CommandRouter`, replays the event log on boot and redelivers any enqueued notification with no durable terminal outcome (a bare attempt or a retryable failure is redelivered; only a recorded success or non-retryable failure is terminal), subscribes to projection broadcasts, and records attempted/succeeded/failed delivery events without changing run status. Within one dispatcher process lifetime a notification is delivered at most once, even if both replay and a live projection event observe it. Configure `config :foreman_server, :messaging` with `enabled`, `provider`, `event_classes`, `dedupe_window_ms`, `run_update_rate_limit_ms`, and provider destinations (`telegram: [token:, chat_id:]`, `slack: [webhook_url:]` or `webhook: [url:, secret:, allow_insecure_http:, allow_private_hosts:]`; a webhook URL must be https with no userinfo and a public host unless the matching `allow_*` opt-out is set; a Slack webhook URL is held to the same rules with no opt-out). The environment wires one provider: `FOREMAN_NOTIFY_WEBHOOK_URL`, `FOREMAN_NOTIFY_TELEGRAM_BOT_TOKEN` + `FOREMAN_NOTIFY_TELEGRAM_CHAT_ID` (both required) or `FOREMAN_NOTIFY_SLACK_WEBHOOK_URL`; a mix of providers' variables, or one Telegram variable alone, aborts boot. Telegram and Slack delivery is not yet verified against the live services (the webhook is). Provider errors and rendered text are redacted before persistence/logging; `foreman doctor` reports whether notifications are off, on and able to deliver, or on but not able to.

## PR watching and auto-fix

Foreman can watch the PRs of its runs (`ForemanServer.PrWatcher`; polling is opt-in with `FOREMAN_PR_MONITOR_ENABLED=true`, webhooks with `FOREMAN_GITHUB_WEBHOOK_SECRET`), show them with `foreman run prs <run-id>`, and start bounded fix threads for failing CI, review comments and conflicts (`foreman run fix-ci|address-comments|resolve-conflicts`). Merging remains operator-only. See `docs/user-guide.md` (PR watching and auto-fix).
