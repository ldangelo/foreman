---
document_id: TRD-2026-7b4a3944
version: 1.0.0
status: Draft
date: 2026-07-29
prd_reference: PRD-2026-7b4a3944
prd_version: 1.0.1
architecture_approach: Staged PR Slices (Option C — 7 slices)
total_tasks: 29
total_test_tasks: 17
design_readiness_score: 4.0
trd_micro_uuid: 7b4a3944
---

# TRD: Go/Elixir CQRS Slice — Functional Parity Gaps

## Architecture Decision

### Chosen Approach: Staged PR Slices (Option C)
Seven shippable PRs ordered by the dependency graph, each leaving the codebase test-green and independently reviewable.

### Alternatives Considered

**Option A — Minimal Incremental**
Must-only scope. Defers all Should/Could to a later phase. Fastest initial ship but leaves large functional gaps.

**Option B — Complete Gap Closure**
Full PRD scope in one coordinated push. Highest upfront effort, largest blast radius, highest risk of review delays.

**Option C — Staged PR Slices (Chosen)**
7 PRs ordered by dependency:
1. Shared inbox schema + project registry/store/supervisor + planning flow (foundational)
2. Phase aggregate + Run aggregate + BoardItemStateMachine (Phase ships first; others depend on it)
3. Overwatch worker runtime + crash loop + env isolation (depend on Run)
4. Unified ingestion + external triggers + PR lifecycle + recovery + VCS
5. Config parity + workflow templates
6. Debug/Ops (LiveView + operations helpers)
7. Test parity + NFRs (observability + scale limits)

**Key dependency resolution — REQ-007/008 cycle:**
The PRD dependency map shows REQ-007 → REQ-008 and REQ-008 → REQ-007. This is a genuine cycle. Resolution: TRD-001 (SharedInbox command/event schema) is added as a foundational task. Both ingestion (REQ-007) and external trigger polling (REQ-008) depend on the shared schema — not on each other. The cycle is broken at the schema layer.

### Rationale
- Matches the natural dependency graph
- Foundational work (project infra, SharedInbox schema, PlanningFlow) ships in PR1
- Phase aggregate (PR2) enables Run aggregate and BoardItemStateMachine (also PR2)
- Worker runtime (PR3) follows from Run aggregate (PR2)
- Ingestion and PR lifecycle share no direct dependencies, grouped in PR4
- Config parity is independent, ships in PR5
- Debug/Ops (PR6) follows the core feature PRs
- Test parity + NFRs are cross-cutting, shipped last (PR7)
---

## System Architecture

### Component Map

```
packages/foreman_server/
├── lib/
│   ├── foreman_server/
│   │   ├── aggregate/
│   │   │   ├── actor.ex          # existing — supervised GenServer
│   │   │   └── supervisor.ex     # existing — Aggregate supervisor
│   │   ├── command_router.ex     # existing — sole append point
│   │   ├── event_store.ex        # existing — Commanded adapter
│   │   ├── projection_store.ex    # existing
│   │   ├── recovery.ex           # existing — recovery scanner
│   │   ├── overwatch.ex          # rewrite (PR3)
│   │   ├── inbox/
│   │   │   ├── poller.ex         # existing
│   │   │   ├── shared_schema.ex  # new — TRD-001/TRD-006 (SharedInbox schema + ingestion)
│   │   │   ├── attach_bridge.ex  # new — TRD-014
│   │   │   └── migration_importer.ex # new — TRD-014
│   │   ├── aggregates/
│   │   │   ├── project.ex        # new — TRD-005
│   │   │   ├── run.ex            # new — TRD-009
│   │   │   ├── phase.ex          # new — TRD-008
│   │   │   ├── board_item_state_machine.ex # new — TRD-010
│   │   │   ├── planning_flow.ex  # new — TRD-007
│   │   │   ├── run_aggregate.ex # alias/resolver — TRD-009
│   │   │   └── phase_aggregate.ex # alias/resolver — TRD-008
│   │   ├── project/
│   │   │   ├── registry.ex       # new — TRD-002
│   │   │   ├── store.ex          # new — TRD-004
│   │   │   └── supervisor.ex     # new — TRD-003
│   │   ├── vcs/
│   │   │   └── adapter.ex        # new — TRD-018
│   │   ├── pr/
│   │   │   ├── associate.ex     # existing — expand — TRD-016
│   │   │   ├── gate.ex           # new — TRD-017
│   │   │   └── monitor.ex        # new — TRD-017
│   │   ├── scheduler/
│   │   │   └── runtime.ex        # new — TRD-021
│   │   ├── debug/
│   │   │   └── views.ex          # new — TRD-026
│   │   └── operations/
│   │       └── helpers.ex        # new — TRD-027
│   ├── events/                   # 84 existing typed events
│   └── commands/                 # 11 existing typed commands
├── config/
│   ├── config.exs                # existing
│   ├── dev.exs                   # new — TRD-022
│   ├── test.exs                  # new — TRD-023
│   └── prod.exs                  # new — TRD-024
├── priv/
│   └── defaults/workflows/        # 6 YAML templates — TRD-025
└── test/
    ├── foreman_server/
    │   ├── overwatch_test.exs            # new — TRD-011-TEST
    │   ├── recovery_test.exs             # existing — expand — TRD-019-TEST
    │   ├── run_aggregate_test.exs       # new — TRD-009-TEST
    │   ├── phase_aggregate_test.exs     # new — TRD-008-TEST
    │   ├── board_item_state_machine_test.exs # new — TRD-010-TEST
    │   ├── ingestion_test.exs            # new — TRD-033-TEST
    │   ├── pr_lifecycle_test.exs         # new — TRD-034-TEST
    │   ├── vcs_adapter_test.exs          # new — TRD-035-TEST
    │   ├── project_infra_test.exs        # new — TRD-036-TEST
    │   ├── config_parity_test.exs        # new — TRD-037-TEST
    │   ├── workflow_templates_test.exs   # new — TRD-025-TEST
    │   ├── planning_flow_test.exs       # new — TRD-007-TEST
    │   ├── worker_environment_test.exs  # new — TRD-013-TEST
    │   ├── telemetry_test.exs           # new — TRD-040-TEST
    │   ├── durability_scale_test.exs    # new — TRD-041-TEST
    │   └── operations_helpers_test.exs  # new — TRD-027-TEST
    ├── foreman_server_web/live/
    │   └── debug_views_test.exs         # new — TRD-026-TEST
    └── architecture/
        └── event_store_enforcement_test.exs # existing — expand
```

### Data Flow

```
Caller (Phoenix HTTP)
    │
    ▼
CommandRouter.dispatch(command)   ◄── sole append point
    │
    ├──► Aggregate.Actor          ◄── supervised GenServer
    │         │
    │         ├──► aggregate_module.handle_command(state, cmd)
    │         │         │
    │         │         └──► returns event_spec or {:ok, nil}
    │         │
    │         └──► aggregate_module.apply_event(state, event)
    │
    └──► EventStore.append_to_stream   ◄── Commanded adapter

ProjectionStore   ◄── Projection handlers consume events
Recovery          ◄── Scans projections on startup
Overwatch         ◄── Tracks worker liveness; emits WorkerHeartbeat/Exited
ProjectRegistry   ◄── Name-to-pid mapping for project process tree
ProjectSupervisor ◄── OTP supervisor for project process tree
```

### Key Design Decisions

1. **All mutations route through `CommandRouter`** — no direct `append_to_stream`. Architecture test `event_store_enforcement_test.exs` enforces this.
2. **Aggregate state always a `%State{}` struct** — `%State{state | field: value}` updates; no `Map.merge`; no `struct/2`.
3. **Event structs typed** — `@enforce_keys`, `@type t`, `@derive Jason.Encoder`.
4. **Project infrastructure is dedicated** — `ProjectRegistry` + `ProjectSupervisor` are not shared with `Aggregator.supervisor`.
5. **Ingestion cycle broken at schema layer** — `SharedInbox` command/event schema is the common dependency for both ingestion paths.
6. **VCS adapter is an abstraction** — routes through `CommandRouter`, emits typed events, retries 3× exp backoff for transient failures.

---

## Master Task List

### PR 1: Shared Inbox Schema + Project Infrastructure
**Shippable State:** Projects can be registered and supervised; a shared inbox command/event schema is available for both ingestion paths and external triggers.

- [x] **TRD-001** SharedInbox command and event schema | 2h | [satisfies ARCH] | Validates: — | AC: Create `packages/foreman_server/lib/foreman_server/inbox/shared_schema.ex` defining `StartInboxItem` command struct, `InboxItemStarted` event struct, and `InboxItemCorrelationId` behaviour; both attach-bridge ingestion (TRD-006/014) and external trigger polling (TRD-015) route through this schema, breaking the REQ-007↔REQ-008 cycle at the schema layer
  - [x] `InboxItemStarted` event: `%InboxItemStarted{correlation_id, source, payload, timestamp}` (with `@enforce_keys`, `@derive Jason.Encoder`)
  - [x] `InboxItemDeduped` event: `%InboxItemDeduped{correlation_id, source}` emitted on dedupe hit
  - [x] Dedupe window configurable via `:inbox_dedupe_window_seconds` in `Application.get_env(:foreman_server, :inbox_dedupe_window_seconds)`
  - [x] New `SharedInbox` module under `packages/foreman_server/lib/foreman_server/inbox/` exports `ingest/2`
  - [x] `InboxItemCorrelationId` behaviour: `correlation_id(command_or_payload) :: String.t()`
  - [x] **Note:** main has no `inbox/` subdirectory; only top-level `inbox.ex` (run-agent mail orchestrator, unrelated). `SharedInbox` is a NEW ingestion schema, not a port of the existing one.

- [x] **TRD-002** ProjectRegistry | 4h | [satisfies REQ-016] | Validates: AC-016-2 | AC: Extend the existing `foreman_server/project_registry.ex` from its current "load-projects + ensure-supervisors-started" contract to a name→pid directory backed by a `keys: :unique` `:project_registry` Registry. The registry maps `project_id → ForemanServer.ProjectSupervisor.pid` (the per-project supervisor pid from TRD-003). Aggregate command handling stays synchronous through `CommandRouter` → `AggregateRouter` → `Aggregates.Project.handle_command(loaded_state, cmd)`; there is no per-project aggregate actor process in the registry. On supervisor exit Registry removes the entry automatically. Legacy `active_project_ids/0` and `ensure_project/1` retained for boot-time compatibility
  - [x] Spawn `Registry.start_link(keys: :unique, name: :project_registry)` at application boot
  - [x] `ProjectRegistry.via(project_id)` returns `{:via, Registry, {:project_registry, project_id}}` — passed by `ProjectSupervisor.start_link/1` so the supervisor's pid is auto-registered on start, auto-unregistered on exit
  - [x] `ProjectRegistry.lookup/1` returns the supervisor pid or `nil` via `Registry.lookup/2`
  - [x] `active_project_ids/0` queries Registry via `Registry.select/2`
  - [x] `ensure_project/1` retained unchanged (delegates to existing boot-time `start_project/1`)
- [x] **TRD-003** ProjectSupervisor | 3h | [satisfies REQ-016] | Validates: AC-016-1 | AC: Migrate `foreman_server/project_supervisor.ex` from the current per-project `GenServer` (which holds `%Project{}` state and exposes `project/1`) into a TWO-MODULE OTP topology. The new `ForemanServer.ProjectSupervisor` is an OTP `Supervisor` that owns the per-project process tree. The existing per-project GenServer is renamed to `ForemanServer.ProjectState` to drop the supervisor-name collision; its current API (`start_link(%Project{})`, `project/1`, `%Project{}` state) is preserved verbatim. `ProjectState` becomes the FIRST real child of `ProjectSupervisor`. A crashed `ProjectState` is restarted with `:permanent` — satisfying AC-016-1 and TRD-036-TEST. Aggregate command handling stays synchronous through `CommandRouter` → `AggregateRouter` → `Aggregates.Project.handle_command(loaded_state, cmd)`. Project fan-out remains driven by `ForemanServer.ProjectDynamicSupervisor`. Future per-project workers (per-project attach-bridge state, per-project integration inbox state, per-project PR monitor association, per-project VCS adapter instance) are added later by `Supervisor.start_child/2` as concrete long-lived workers become necessary. TRD-003 explicitly does NOT migrate the project %Project{} state split — that is left to TRD-004 and TRD-005
  - [x] Create the new `ForemanServer.ProjectSupervisor` (`use Supervisor`) at the same file path; it has no `:global` `via/0` and does not store project state in its own state
  - [x] Rename the existing per-project GenServer module from `ForemanServer.ProjectSupervisor` to `ForemanServer.ProjectState`; preserve its API (`start_link(%Project{} = project)`, `project/1`) and its current `%Project{}`-typed state verbatim
  - [x] `ForemanServer.ProjectSupervisor.start_link(%Project{id: project_id} = project)` calls `Supervisor.start_link(__MODULE__, project, name: ProjectRegistry.via(project_id))` so the per-project supervisor pid is auto-registered in `:project_registry` on start and auto-unregistered on exit
  - [x] `ForemanServer.ProjectSupervisor.init/1` returns `Supervisor.init([{ProjectState, project}], strategy: :one_for_one, max_restarts: 5, max_seconds: 10)` — `ProjectState` is the single real child in this PR
  - [x] `ForemanServer.ProjectState.child_spec/1` declares `restart: :permanent`, `type: :worker`, `id: project.id` so a crashed `ProjectState` is restarted, never `:transient`
  - [x] `ProjectRegistry.start_project/1` (already called by `ensure_project/1`) is updated to build the new tree: `child_spec = Supervisor.child_spec({ProjectSupervisor, project}, id: project.id)` + `DynamicSupervisor.start_child(ForemanServer.ProjectDynamicSupervisor, child_spec)`
  - [x] The migration preserves the legacy `ProjectRegistry.start_project/1`-driven boot-time fan-out by calling `ensure_project/1` exactly as today; no new boot sequence is introduced
- [x] **TRD-004** ProjectStore | 4h | [satisfies REQ-016] | Validates: AC-016-3 | AC: Given project configuration is persisted, when `ProjectStore.save/2` is called, then a `ProjectRegistered` or `ProjectUpdated` event is appended through `CommandRouter` and projected via `ProjectionStore`
  - [x] **Ground truth:** `foreman_server/project_store.ex` exists as a term-file store (`@project_store_path` via `:erlang.term_to_binary` + `Application.get_env(:foreman_server, :project_store_path)` fallback). NOT yet event-sourced. `project_registry.ex`'s `init/1` calls `ProjectStore.load_projects/0` and starts supervisors via `ProjectSupervisor.start_link(%Project{})`. This task migrates the on-disk persistence onto the event store; the surface API stays.
  - [x] `ProjectStore.dispatch/1` routes commands through `CommandRouter` → `aggregates/project.ex handle_command/2` → `EventStore.append_to_stream`; supported commands: `project.register`, `project.update`, `project.archive`.
  - [x] `ProjectStore.list/0` reads from `ProjectionStore` (post-migration). During the migration window, projects not yet projected fall back to the existing term-file via `load_projects/0` only when `ProjectionStore.project/1` returns `nil`.
  - [x] `ProjectStore.get/1` reads a single project projection via `ProjectionStore.project/1`.
  - [x] Migration is idempotent: term-file is read exactly once at boot to seed the projection; subsequent writes are event-sourced only. After first boot, `load_projects/0` returns `[]` when no term-file exists.

- [x] **TRD-005** Project aggregate | 3h | [satisfies REQ-016] | Validates: AC-016-1, AC-016-2, AC-016-3 | AC: Given a project aggregate is started, when `RegisterProject` command is dispatched, then `ProjectRegistered` event is appended; `ProjectUpdated` command updates config; aggregate uses `%State{}` struct
  - [x] **Ground truth:** `foreman_server/aggregates/project.ex` already implements the `ForemanServer.Aggregate` behaviour as a callback module (plain map state `%{exists?: false, status: nil, config: %{}}`, `Map.merge`-style updates). This task migrates the callback to typed-struct pattern matching without changing the command/event contract that other modules already depend on.
  - [x] Replace the map state with `defstruct [:exists?, :status, :config, :registered_at, :updated_at]` on `ForemanServer.Aggregates.Project.State`. `initial_state/0` returns `%State{exists?: false, status: nil, config: %{}}`.
  - [x] `apply_event/2` branches on `ForemanServer.Aggregate.event_type/1` and updates the struct via `%State{state | field: value}` (no `Map.merge`, no `struct/2`).
  - [x] `handle_command/2` for `RegisterProject`, `UpdateProject`, `ArchiveProject` validates required keys via existing `Aggregate.required_binary/2` helpers; emits the same event payload fields as today so projections remain compatible.
  - [x] RunStart gating: `handle_command/2` for `project.run.start` rejects with `{:error, :project_archived}` when `state.status == :archived`; rejects with `{:error, :project_not_registered}` when `state.exists? == false`. (Run aggregate consumes this gate via AC-016-3.)

- [x] **TRD-006** Integration ingestion via inbox/poller | 3h | [satisfies REQ-007] | Validates: AC-007-2, AC-007-4 | AC: Given an integration ingestion webhook arrives, when it is received, then `SharedInbox.ingest/2` normalizes to an `InboxItem` and routes through `Inbox.Poller`; deduped items emit `InboxItemDeduped` and return existing delivery status
  - [x] **Ground truth:** main has no `Inbox.Poller` module and no `foreman_server/inbox/` subdirectory. The top-level `inbox.ex` (`ForemanServer.Inbox`, 288 lines) is the run-agent mail-thread orchestrator — unrelated to ingestion. This task creates the new ingestion poller.
  - [x] Create `packages/foreman_server/lib/foreman_server/inbox/poller.ex` (`ForemanServer.Inbox.Poller`) using `GenServer`; children are fans of the ingestion schema from TRD-001.
  - [x] `Inbox.Poller.start_link/1` accepts `poll_interval_ms`, `phases` (list of integration source ids), and `shared_inbox` (an optional `pid` or module reference for `SharedInbox`); named via `name: ForemanServer.Inbox.Poller`.
  - [x] On `:tick` (scheduled via `Process.send_after/3`), polls each configured integration source for pending items; for each item, calls `SharedInbox.ingest/2` which handles dedupe via `InboxItemDeduped`.
  - [x] Returns `%{source: source, fetched: non_neg_integer, deduped: non_neg_integer}` via telemetry; dedupe hit returns the existing delivery status without re-processing.

- [x] **TRD-007** PlanningFlow aggregate | 3h | [satisfies REQ-017] | Validates: AC-017-1, AC-017-2 | AC: Given `plan.prd` or `plan.trd` command is dispatched, when `PlanningFlow.handle_command/2` processes it, then `PlanningFlowStarted` event is appended through CommandRouter; trace events append through existing aggregate infrastructure
  - [x] **Ground truth:** `foreman_server/aggregates/planning_flow.ex` already implements the `ForemanServer.Aggregate` behaviour as a callback module (plain map state). This task migrates the callback to typed-struct pattern matching.
  - [x] Replace the map state with `defstruct [:exists?, :prd_id, :trd_id, :phases, :started_at, :completed_at]` on `ForemanServer.Aggregates.PlanningFlow.State`.
  - [x] `handle_command/2` for `plan.prd`, `plan.trd`, `plan.phase.start`, `plan.phase.complete`, `plan.flow.complete` validates required payload via existing `Aggregate.required_binary/2` helpers.
  - [x] `apply_event/2` branches on `Aggregate.event_type/1` and updates via `%State{state | field: value}` only — no `Map.merge` / `struct/2`.
  - [x] Trace events (`PlanningFlowTraceAppended`, etc.) append through existing aggregate infrastructure unchanged.

---

### PR 2: Phase Aggregate + Run Aggregate + BoardItemStateMachine
**Shippable State:** Phases can be started and completed with optimistic concurrency; runs can transition through active/terminal states with idempotent complete; board items enforce valid status transitions.

- [x] **TRD-008** Phase aggregate | 5h | [satisfies REQ-005] | Validates: AC-005-1, AC-005-2, AC-005-3 | AC: Given a phase is active, when `StartPhase` is dispatched, then `PhaseStarted` is appended and state transitions to active; given two `CompletePhase` commands race, when the second append uses wrong expected version, then append fails with concurrency conflict and actor retries with correct version
  - [x] **Ground truth:** `foreman_server/aggregates/phase.ex` already implements the `ForemanServer.Aggregate` behaviour as a callback module. Current state is a plain map `%{exists?: false, status: nil, attempt: 0}`. `apply_event/2` does `Map.merge(payload)` (which carries **any caller-supplied keys**, including timestamps) and then `Map.put/3` for `exists?`, `status` (a **string** like `"in_progress"`, `"completed"`, `"failed"`, `"timed_out"`, `"retrying"`, `"skipped"`), and `terminal?`. The command emitter at line 54 does `payload: Map.merge(payload, %{run_id: run_id, phase_id: phase_id})` — the **first** argument is the caller's payload, so caller-supplied keys (timestamp fields such as `started_at`, `completed_at`, etc.) flow into the event payload ver…
  - [x] `defstruct [:exists?, :status, :attempt, :terminal?, :run_id, :phase_id, :started_at, :completed_at, :failed_at, :timed_out_at, :retried_at, :skipped_at]` on `ForemanServer.Aggregates.Phase.State`. **Initial defaults must preserve current behaviour**: `exists?: false`, `status: nil`, `attempt: 0` (the existing initial state). The remaining fields (`terminal?`, `run_id`, `phase_id`, and the timestamps) default to `nil` so that the struct constructed from `%State{}` matches the current `initial_state/0` return value. The `status` field is a **string** to preserve the existing vocabulary (`"in_progress"`, `"completed"`, `"failed"`, `"timed_out"`, `"retrying"`, `"skipped"`) so projection compatibility is maintained.
  - [x] **Required payload keys (validated by `Aggregate.required_binary/2`):** `run_id` and `phase_id` for every command. **Caller-supplied optional payload keys** (e.g. `started_at`, `completed_at`, `failed_at`, `timed_out_at`, `retried_at`, `skipped_at`, or any other extension key) are still present in the emitted event payload (the `Map.merge(payload, %{run_id: ..., phase_id: ...})` behaviour is preserved), but **exact-field replay retains only the fields named in the struct** — caller-supplied keys outside the struct are dropped from aggregate state. Projection channels (in `ProjectionStore`) remain the source of truth for any caller-supplied fields that callers need to read back; this is the explicit behaviour change vs. the current `Map.merge(payload)…
  - [x] `handle_command/2` for `phase.start`, `phase.complete`, `phase.fail`, `phase.timeout`, `phase.retry`, `phase.skip` validates required payload keys via `Aggregate.required_binary/2`; emits the same `stream_id`, `event_type`, and merged payload as today so projections remain compatible. The refinement is internal-only; the commanded payload does not change.
  - [x] `apply_event/2` branches on each of the six event names using exact-field updates. For `PhaseStarted`: `%State{state | exists?: true, status: "in_progress", run_id: ..., phase_id: ..., started_at: Map.get(payload, :started_at)}`. For `PhaseCompleted`: `%State{state | status: "completed", terminal?: true, completed_at: Map.get(payload, :completed_at)}`. For `PhaseFailed`: `%State{state | status: "failed", terminal?: true, failed_at: Map.get(payload, :failed_at)}`. For `PhaseTimedOut`: `%State{state | status: "timed_out", terminal?: true, timed_out_at: Map.get(payload, :timed_out_at)}`. For `PhaseRetried`: `%State{state | exists?: true, attempt: state.attempt + 1, status: "retrying", terminal?: false, retried_at: Map.get(payload, :retried_at)}`. For `P…
  - [x] Terminal guards are preserved as-is: `reject_terminal/1` reads `state.terminal?`; `reject_terminal_for_non_retry/2` compares `state.status` against the **strings** `"failed"`, `"timed_out"`, `"retrying"` (current behaviour matches `status in ["failed", "timed_out", "retrying"]`). The struct migration does not atomize status — the string convention is preserved end-to-end. `attempt` arithmetic (`Map.update(:attempt, 1, &(&1 + 1))` becomes `state.attempt + 1`) is preserved by the migration.

- [x] **TRD-009** Run aggregate | 6h | [satisfies REQ-004] | Validates: AC-004-1, AC-004-2, AC-004-3, AC-004-4 | AC: Given a run is active, when `CompleteRun` dispatched on a terminal run, then `RunAlreadyCompleted` event is appended and state unchanged (idempotent); given run aggregate restarts, when `Aggregate.load/2` is called, then full stream is replayed and correct terminal/non-terminal state is restored
  - [x] **Ground truth:** `foreman_server/aggregates/run.ex` already implements the `ForemanServer.Aggregate` behaviour as a callback module (plain map state with terminal-statuses MapSet). This task migrates to typed struct + adds `run.cancel` and the `RunAlreadyCompleted` idempotency contract.
  - [x] `defstruct [:exists?, :project_id, :phase_id, :run_id, :status, :terminal?, :attempt, :started_at, :completed_at, :failed_at, :cancelled_at, :last_event_version]` on `ForemanServer.Aggregates.Run.State` — every field referenced by an existing `Map.merge(payload)` clause on `RunStarted`/`RunCompleted`/`RunFailed`/`RunCancelled`.
  - [x] `handle_command/2` for `run.start`, `run.complete`, `run.fail`, `run.cancel` validates payload via existing `Aggregate.required_binary/2` helpers; rejects `CompleteRun` on a `terminal? == true` run with `RunAlreadyCompleted` (no state change, event emitted but ignored by `apply_event/2`).
  - [x] `apply_event/2` branches on each of `RunStarted`/`RunCompleted`/`RunFailed`/`RunCancelled`/`RunAlreadyCompleted` and updates via `%State{state | field: value}` only — no `Map.merge`. The `RunAlreadyCompleted` clause returns `state` unchanged.
  - [x] Replay via `Aggregate.load/2`: existing `Actor` already restores state. Verify in `TRD-009-TEST` that terminal/non-terminal state is preserved across restart.
- [x] **TRD-010** BoardItemStateMachine aggregate | 4h | [satisfies REQ-006] | Validates: AC-006-1, AC-006-2 | AC: Given an invalid status transition (e.g., `closed` → `in_progress`), when the command is dispatched, then it is rejected with `:invalid_transition` error
  - [x] **Ground truth:** main has top-level `foreman_server/board_item_state_machine.ex` but it is a plain vocabulary mapper (`@lifecycle_statuses ~w(backlog ready in-progress blocked done)`), NOT an aggregate. There is NO `ForemanServer.Aggregates.BoardItemStateMachine` callback module. This task builds the aggregate layer (the existing vocabulary mapper is preserved as a structural helper and is not deleted).
  - [x] Create `foreman_server/aggregates/board_item_state_machine.ex` (`ForemanServer.Aggregates.BoardItemStateMachine`, behaviour `ForemanServer.Aggregate`).
  - [x] `defstruct [:exists?, :status, :item_id, :previous_status, :updated_at]` on `ForemanServer.Aggregates.BoardItemStateMachine.State`.
  - [x] Valid transitions table: `backlog → in_progress → in_review → done`; `backlog → blocked → backlog`; `done` is terminal. Rejected transitions return `{:error, :invalid_transition}`.
  - [x] `handle_command/2` enforces the transition table; `apply_event/2` updates via `%State{state | status: ..., previous_status: state.status, updated_at: ...}` (previous_status derived from prior stream state, never from caller-controlled payload).
  - [x] Migration: existing `ForemanServer.BoardItemStateMachine` (top-level mapper) stays for code that already calls `valid_status?/2` and the lifecycle constant; the aggregate is the new authoritative writer.

---

### PR 3: Overwatch Worker Runtime + Crash Loop + Env Isolation
**Shippable State:** Workers are launched and tracked with OTP supervision; zombie workers are cleaned up and crash loops are detected; workers receive isolated environment configs.

- [ ] **TRD-011** Overwatch worker runtime (rewrite) | 8h | [satisfies REQ-001] | Validates: AC-001-1, AC-001-2, AC-001-3, AC-001-4, AC-001-5 | AC: Given a worker crashes and restarts, when restarted worker reconnects, then no duplicate work occurs (idempotency via aggregate version + command dedup); given worker unresponsive (no heartbeat for 60s), when timeout elapses, then run is marked `WorkerUnresponsive` and recovery is triggered
  - [ ] **Ground truth:** `foreman_server/overwatch.ex` already exists — but as a `GenServer` that owns **`phases` (run-agent phase state) and `steering` (tool-policy guard)** for the existing Claude/Tau coding sessions. It is NOT a worker-lifecycle supervisor; it does NOT have a `WorkerSupervisor`, `Tracker`, or `LaunchWorker` sub-namespace. This task adds the worker-runtime sub-modules; the existing steering GenServer stays at its current path and is renamed to `Overwatch.Steering` to leave room for the new sub-namespace.
  - [ ] Rename `foreman_server/overwatch.ex`'s module from `ForemanServer.Overwatch` to `ForemanServer.Overwatch.Steering` (preserves the steering logic verbatim — `phases`, `steering`, `check_tool/1`, `WorkerHeartbeat` observer).
  - [ ] Create `foreman_server/overwatch/tracker.ex` (`ForemanServer.Overwatch.Tracker`, `GenServer`): per-worker liveness timers (`Process.send_after(:heartbeat_timeout, worker_id, 60_000)`); emits `WorkerStarted`, `WorkerHeartbeat`, `WorkerExited`, `WorkerUnresponsive` through `CommandRouter`.
  - [ ] Create `foreman_server/overwatch/worker_supervisor.ex` (`ForemanServer.Overwatch.WorkerSupervisor`, `use Supervisor`, `strategy: :one_for_one`, child restart `:permanent`).
  - [ ] Create `foreman_server/overwatch/launch_worker.ex` (`ForemanServer.Overwatch.LaunchWorker`, plain module): spawns worker process, links to tracker via `GenServer.cast({:track_worker, ...})`, idempotency via `command_id` handled by `Aggregate.Actor`.
  - [ ] All worker-lifecycle events (`WorkerStarted`/`Heartbeat`/`Exited`/`Unresponsive`) append through `CommandRouter` only.
  - [ ] Orphan worker cleanup: `tracker.ex` issues `Process.monitor` on the worker pid; on `DOWN` (including `:noconnection` from a vanished parent), the slot is released and `WorkerExited` is recorded.
  - [ ] Heartbeat timeout: 60 seconds (`@heartbeat_timeout_ms 60_000`). After 3 consecutive timeouts (CRASH_LOOP_THRESHOLD), `CrashLoopDetector` (TRD-012) emits `WorkerCrashed`.
- [ ] **TRD-012** Crash loop detection | 4h | [satisfies REQ-002] | Validates: AC-002-1, AC-002-2 | AC: Given a worker restarts more than 3 times within a 5-minute window, when threshold is exceeded, then worker is marked `WorkerCrashed` and run is paused with clear error; given orphan worker (parent node gone), when `Overwatch` detects orphan, then worker is cleaned up and slot is released
  - [ ] **Ground truth:** main has no `CrashLoopDetector` module. `WorkerUnresponsive`/`WorkerCrashed` events do not exist on main. `CrashLoopDetector` is genuinely new; the orphan-cleanup contract is shared with `Overwatch.Tracker` (TRD-011) — co-ordinate so the tracker emits `WorkerExited` on `DOWN`.
  - [ ] Create `foreman_server/overwatch/crash_loop_detector.ex` (`ForemanServer.Overwatch.CrashLoopDetector`, `GenServer`): tracks restart timestamps per worker_id in a sliding window.
  - [ ] Sliding window: 5 minutes (`@window_ms 300_000`); threshold: 3 restarts (`@threshold 3`).
  - [ ] On threshold exceeded: emit `WorkerCrashed` event through `CommandRouter` (no direct `append_to_stream`); pause run by emitting `RunPaused` event.
  - [ ] Orphan detection: `Overwatch.Tracker` (TRD-011) `Process.monitor`s the worker pid; on `DOWN` (including `:noconnection`) the tracker releases its slot AND notifies `CrashLoopDetector` to remove the worker entry from its restart history.
- [x] **TRD-013** Worker environment isolation | 3h | [satisfies REQ-003] | Validates: AC-003-1, AC-003-2 | AC: Given a worker is launched, when it starts, then it receives a complete environment map from project's registered configuration; given config changes while worker is running, when new worker is launched for same run, then new config values take effect; config changes do not apply mid-run without worker restart
  - [x] **Ground truth:** `foreman_server/worker_environment.ex` (`ForemanServer.WorkerEnvironment`, 4FE3) already exposes `prepare/1` returning `%{env: ..., stripped: ..., scoped_secret_keys: ...}`. This task adds the **project-sourced** env path; the existing `prepare/1` semantic is preserved.
  - [x] Add `WorkerEnvironment.build_env_map(project_id) :: %{required(String.t()) => String.t()}` reading the project's registered configuration from `ProjectionStore.project(project_id)`.
  - [x] Env map is passed to `Overwatch.LaunchWorker.spawn/3` (TRD-011) as startup options. (Integration contract: `WorkerLauncher.launch/3` calls `WorkerEnvironment.build_env_map/1` and merges with `worker_env/0`; base env wins on collision. `Overwatch.LaunchWorker.spawn/3` is TRD-011's deliverable.)
  - [x] Worker reads env once at startup; no mid-run injection — verified in `TRD-013-TEST`.
  - [x] Existing `WorkerEnvironment.prepare/1` remains for ad-hoc env prep independent of a project.
---

### PR 4: Unified Ingestion + External Triggers + PR Lifecycle + Recovery + VCS
**Shippable State:** Webhook payloads are normalized and routed through Inbox.Poller; external triggers are polled when push webhooks are unavailable; PR associations sync via GitHub webhooks with polling fallback; recovery scanner detects interrupted runs and re-dispatches; VCS operations route through an abstraction with retry.

- [ ] **TRD-014** Attach-bridge ingestion adapter | 3h | [satisfies REQ-007] | Validates: AC-007-1, AC-007-3 | AC: Given an attach-bridge webhook arrives, when it is received, then `AttachBridgeAdapter.normalize/1` transforms the payload into an `InboxItem`; specialized attach-bridge behaviour (streaming metadata, connection lifecycle) is preserved in the adapter before normalization; given a migration import is dispatched, when it is processed, then it routes through `CommandRouter` and appends migration events
  - [ ] **Ground truth:** `foreman_server/attach_bridge.ex` (`ForemanServer.AttachBridge`) already exists with `request_attach/1`, `interrupt_phase/1`, `resume_after_interrupt/1` — connection/streaming semantics for the existing bridge CLI. `foreman_server/migration_importer.ex` (`ForemanServer.MigrationImporter`, 575 lines) exists. NEITHER file routes through `CommandRouter`. This task adds ingestion adapters without removing the existing bridge/streaming API.
  - [ ] Add `AttachBridgeAdapter.normalize/1` and `AttachBridgeAdapter.ingest/1` as new public functions inside `attach_bridge.ex` (or a sibling `attach_bridge/adapter.ex`); preserves `request_attach/interrupt_phase/resume_after_interrupt` verbatim.
  - [ ] `AttachBridgeAdapter.normalize/1` returns `%{correlation_id, source: "attach_bridge", payload: ...}`; `ingest/1` calls `SharedInbox.ingest/2` (TRD-001) which handles dedupe.
  - [ ] Extend `migration_importer.ex`: route its event-appending path through `CommandRouter.dispatch/2` (no direct `EventStore.append_to_stream`); keep existing migration validation logic intact.
  - [ ] Dedup by `correlation_id` from `SharedInbox` schema (TRD-001).
- [ ] **TRD-015** External trigger polling (pull fallback) | 3h | [satisfies REQ-008] | Validates: AC-008-1, AC-008-2 | AC: Given an external system cannot push webhooks, when a pull-based inbox poll is configured, then the poller periodically fetches pending triggers; given external trigger webhook arrives, when it is received, then it is routed to the appropriate handler and delivery status is tracked
  - [ ] **Ground truth:** main has `foreman_server/aggregates/external_trigger.ex` — a callback aggregate (`ExternalTriggerCommand`/`CommandAccepted`/`ExternalWorkerObserved`) for **deduping accepted triggers**. It is NOT a polling process and there is no `TriggerPoller` GenServer or `TriggerWebhookController`. This task adds the polling fan-out + the webhook controller; the existing aggregate is the per-trigger dedupe destination.
  - [ ] Create `foreman_server/trigger_poller.ex` (`ForemanServer.TriggerPoller`, `GenServer`): configurable interval (`@poll_interval_ms 60_000` default, override via `Application.get_env/2`), calls the external-trigger endpoint, normalises each item through `SharedInbox.ingest/2`.
  - [ ] Create `foreman_server_web/controllers/trigger_webhook_controller.ex` (`ForemanServerWeb.TriggerWebhookController` Phoenix controller): POST `/api/triggers/webhook` → `SharedInbox.ingest/2` with dedupe via the existing `ExternalTrigger` aggregate.
  - [ ] Delivery status tracked in `ProjectionStore` via the existing `ExternalTrigger` event vocabulary (`CommandAccepted` → projected as `accepted?`).
  - [ ] Webhook ingestion shares the same path as polling ingestion (`SharedInbox.ingest/2` → `ExternalTrigger` aggregate dedupe).
- [ ] **TRD-016** PR association | 2h | [satisfies REQ-009] | Validates: AC-009-1 | AC: Given a run completes, when operator provides PR URL or identity, then `PrAssociate.store/2` stores the association and emits `PrAssociated` through `CommandRouter`
  - [ ] **Ground truth:** main has no `PrAssociate` module. The PR-lifecycle modules that exist (`pr_monitor.ex`, `pr_gate.ex`) are observation/policy modules — not association storage. This task is genuinely new.
  - [ ] Create `foreman_server/pr/associate.ex` (`ForemanServer.Pr.Associate`, plain module).
  - [ ] `PrAssociate.store(run_id, pr_url) :: {:ok, pr_association_id}` dispatches the command via `CommandRouter` (`CommandRouter.dispatch(%{type: "pr.associate", payload: %{run_id: run_id, pr_url: pr_url}})`).
  - [ ] `PrAssociated` event: `%PrAssociated{run_id: ..., pr_url: ..., pr_number: ..., associated_at: ...}` written with `@enforce_keys` and `@derive Jason.Encoder`.
  - [ ] Association storage projected via the existing `ProjectionStore` (`PrAssociation` row keyed by `pr_association_id`).
- [ ] **TRD-017** PR monitor + GitHub webhook | 5h | [satisfies REQ-009, REQ-010] | Validates: AC-009-2, AC-009-3, AC-010-1, AC-010-2 | AC: Given a PR is associated with a run, when GitHub sends webhook (opened/merged/closed/conflicted), then `Webhooks.Github.process/1` processes it and run projection reflects new PR state; if webhooks are missed/reordered, periodic polling fallback reconciles state every 5 minutes; given run is pending merge and PR status is not `open` and not `merged`, then PR gate actively blocks run progression
  - [ ] **Ground truth:** `foreman_server/pr_monitor.ex` (`PrMonitor.GhChecker`, `PrMonitor.CommandHandler`, `PrMonitor.GhWebhookHandler` — 767 lines) and `foreman_server/pr_gate.ex` (`PrGate.observe/1`, `PrGate.merge/1`) already exist. `@default_interval_ms` is currently `60_000` (1 minute), NOT 5 minutes. `PrGate.check/1` does not exist. This task widens the poll interval and adds `check/1`.
  - [ ] Change `@default_interval_ms` in `pr_monitor.ex` from `60_000` to `300_000` (5 minutes); polling cadence preserved as `Process.send_after(self(), :tick, interval_ms)`.
  - [ ] Add `PrGate.check(run_id) :: :ok | {:error, :pr_not_acceptable}` to `pr_gate.ex` reading the current PR state via `ProjectionStore.run_pr/1`; reject when PR is `nil`, `closed`, `draft`, or `conflict`.
  - [ ] Existing `PrGate.observe/1` and `PrGate.merge/1` retained; `check/1` is additive on the same module.
  - [ ] Webhook flow (`GhWebhookHandler.handle/2`) preserved; polling fallback extended to 5-minute cadence.
  - [ ] `PrGate.check/1` invoked from `Run.handle_command/2` for `run.merge_requested` (Run aggregate): rejects with `{:error, :pr_not_acceptable}` until PR is `open` or `merged`.
- [ ] **TRD-018** VCS adapter abstraction | 5h | [satisfies REQ-013] | Validates: AC-013-1, AC-013-2, AC-013-3 | AC: Given VCS operation is dispatched, when it fails transiently, then it retries up to 3 times with exponential backoff; non-transient failures (auth rejection, not found) are not retried; VCS adapter emits `VcsOperationStarted`, `VcsOperationCompleted`, or `VcsOperationFailed` through `CommandRouter`
  - [ ] **Ground truth:** main has `foreman_server/vcs_adapter.ex` — but it is a **worktree helper** (`create_worktree/1`, `cleanup_worktree/1`, `merge_branch/1`) emitted as `vcs.worktree.create/clean/merge` commands in commit `857cb9a8` (already on `main`). There is NO `VcsAdapter` behaviour with `clone/branch/create_pr` callbacks, and no `VcsAdapter.Default` GitHub implementation. This task ADDS the behaviour + GitHub implementation at a new path `vcs/adapter.ex`; the existing worktree helper remains under `vcs_adapter.ex`.
  - [ ] Create `foreman_server/vcs/adapter.ex` (`ForemanServer.VcsAdapter`, `@behaviour` declaring `clone/2`, `branch/2`, `create_pr/2`, `merge_pr/2`).
  - [ ] Create `foreman_server/vcs/adapter/default.ex` (`ForemanServer.VcsAdapter.Default`): GitHub-API implementation, routes through `CommandRouter`.
  - [ ] Retry: 3 attempts (`@max_retries 3`); exponential backoff (`@base_backoff_ms 200`); transient detection: `{:error, %{kind: :transient, ...}}` triggers retry; non-transient (`{:error, %{kind: :auth}}`, `{:error, %{kind: :not_found}}`) abort immediately.
  - [ ] Emits `VcsOperationStarted`, `VcsOperationCompleted`, `VcsOperationFailed` events through `CommandRouter` (no direct `append_to_stream`); events append with `stream_id: "vcs:#{operation_id}"`.
  - [ ] Existing `VcsAdapter` worktree helper (3-function plain module) is preserved at `vcs_adapter.ex` and continues to be the worktree-management path; the new `VcsAdapter` behaviour is a separate contract.
- [ ] **TRD-019** Recovery scanner expansion | 4h | [satisfies REQ-011] | Validates: AC-011-1, AC-011-2, AC-011-3, AC-011-4 | AC: Given server restarts, when `Recovery` GenServer starts, then it scans `ProjectionStore` for interrupted runs and emits recovery events with explicit outcomes; given server restart with pending scheduled fire (intent recorded but pickup unconfirmed), when recovery runs, then fire is re-dispatched to new worker; idempotency preserved via aggregate version and command dedup
  - [ ] **Ground truth:** main has two recovery-shaped modules: `foreman_server/recovery_engine.ex` (`ForemanServer.RecoveryEngine.reconcile/1`, plain function that appends `ExternalWorkerObserved`) and `foreman_server/aggregates/recovery.ex` (callback aggregate). NEITHER is a `Recovery` GenServer with `ScheduledFireRecorded/Confirmed/Skipped` events. This task introduces the `Recovery` GenServer (named under the recovery namespace), keeping both existing modules as helpers.
  - [ ] Create `foreman_server/recovery.ex` (`ForemanServer.Recovery`, `GenServer`): supersedes the `recovery_engine.ex` plain-function role. On `init/1`, the recovery scan runs once via `send(self(), :initial_scan)`; then on each `:scan_tick`, the scan re-runs. Existing `RecoveryEngine.reconcile/1` is delegated to for `ExternalWorkerObserved` events.
  - [ ] Recovery scans `ProjectionStore.runs(filter: :active)` for `interrupted? == true` runs and emits `RunRecoveryStarted` / `RunRecoveryCompleted` (with explicit `outcome: :resumed | :failed`) through `CommandRouter`.
  - [ ] `detect_unconfirmed_intents/0`: queries `ProjectionStore.scheduled_fires(filter: :pending)` and emits `SchedulerIntentStale` events for stale ones; redispatches the original `fire` command through `CommandRouter`. Existing Actor `command_id` dedup ensures the redispatch is idempotent.
  - [ ] Fire-and-track: `ScheduledFireRecorded` (intent) emitted by `Scheduler.Runtime` (TRD-021); `ScheduledFireConfirmed` on worker pickup; `ScheduledFireSkipped` on abandon. Idempotency: existing `Aggregate.Actor` `command_id` dedup covers redispatch.
- [ ] **TRD-020** Stuck-run detection | 2h | [satisfies REQ-012] | Validates: AC-012-1 | AC: Given a run is active, when no phase or worker events have been appended for 15 minutes, then run is flagged `Stuck` in projection and alert is surfaced
  - [ ] **Ground truth:** main has no `StuckDetector` and no `RunFlaggedStuck` event. The Run aggregate exists but does not track inactivity. This task is genuinely new.
  - [ ] Create `foreman_server/stuck_detector.ex` (`ForemanServer.StuckDetector`, `GenServer`): periodic scan via `Process.send_after(self(), :scan, interval_ms)`.
  - [ ] Interval configurable via `Application.get_env(:foreman_server, :stuck_run_check_interval_seconds, 900)` (default 900 s = 15 min); threshold = interval (any run with `last_event_time` older than `now - interval` is flagged).
  - [ ] Scans active runs via `ProjectionStore.runs(filter: :active)`; checks `last_event_time` against the threshold.
  - [ ] On stuck detection: emit `RunFlaggedStuck` event through `CommandRouter` (`stream_id: "run:#{run_id}"`, payload: `%{run_id: run_id, last_event_at: ..., flagged_at: ...}`).
  - [ ] Alert surface: `Telemetry.execute([:foreman, :run, :stuck], %{run_id: run_id}, %{})`.
- [ ] **TRD-021** Scheduler runtime | 5h | [satisfies REQ-011] | Validates: AC-011-3 | AC: Given a scheduled fire is due, when scheduler dispatches, then it records intent (`ScheduledFireRecorded`) and worker confirms on pickup (`ScheduledFireConfirmed`); no fire is lost if scheduler crashes between record and pickup
  - [ ] **Ground truth:** main has `foreman_server/scheduler.ex` (`ForemanServer.Scheduler`, `GenServer` with `tick/1`, `state/0`, `handle_event/1` — 365 lines) and `foreman_server/aggregates/scheduler.ex` (callback aggregate). NEITHER exposes `Scheduler.Runtime` with `record_intent/2`/`confirm_execution/1` and `ScheduledFire*` events. This task adds `Scheduler.Runtime` as a sibling; the existing `Scheduler` keeps its tick semantics.
  - [ ] Create `foreman_server/scheduler/runtime.ex` (`ForemanServer.Scheduler.Runtime`, `GenServer`): consumes task-due ticks from the existing `Scheduler` and persists fire intents before dispatch.
  - [ ] `record_intent(fire_id, run_id)`: appends `ScheduledFireRecorded` event through `CommandRouter` (`stream_id: "scheduler:fire:#{fire_id}"`, payload: `%{fire_id: fire_id, run_id: run_id, recorded_at: ...}`).
  - [ ] `confirm_execution(fire_id)`: appends `ScheduledFireConfirmed` after worker pickup.
  - [ ] Crash recovery: if `Runtime` crashes between record and confirm, `Recovery.detect_unconfirmed_intents/0` (TRD-019) re-dispatches via the original `fire` command. Existing `Aggregate.Actor` `command_id` dedup handles duplicate dispatch idempotently.
  - [ ] Existing `Scheduler` (`foreman_server/scheduler.ex`) and `Scheduler` callback aggregate (`foreman_server/aggregates/scheduler.ex`) remain; `Scheduler.Runtime` is an additional sibling under the `scheduler` sub-directory.

---

### PR 5: Configuration Parity + Workflow Templates
**Shippable State:** The application starts correctly in dev, test, and prod environments; workflow templates are bundled and installable via `foreman init`.

- [ ] **TRD-022** Config/dev.exs | 2h | [satisfies REQ-014] | Validates: AC-014-1 | AC: Given `config/dev.exs` is absent, when application starts in dev mode, then all required runtime configuration is present and loadable — EventStore, ProjectionStore, Phoenix endpoint, Overwatch
  - [ ] **Ground truth:** `packages/foreman_server/config/dev.exs` is currently a 4-line stub (`import Config` + a comment that runtime values such as `FOREMAN_GITHUB_WEBHOOK_SECRET` are read at startup by `ForemanServer.RuntimeInfo` instead of compile-time dev config). This task fills in the missing config while preserving the RuntimeInfo override semantics.
  - [ ] `import Config` at top; `config :foreman_server, :env, :dev`.
  - [ ] Dev EventStore: `config :foreman_server, EventStore, hostname: "localhost", port: 55_432, database: "foreman_dev"`; verbose logging via `Logger.configure(level: :debug)`.
  - [ ] Dev Repo: `config :foreman_server, ForemanServer.Repo, hostname: "localhost", port: 55_432, database: "foreman_dev"`.
  - [ ] Phoenix dev endpoint: `config :foreman_server, ForemanServerWeb.Endpoint, http: [ip: {127, 0, 0, 1}, port: 4766], debug_errors: true, code_reloader: true, watchers: [...]`.
  - [ ] Overwatch enabled + verbose logging: `config :foreman_server, :overwatch, enabled: true, log_level: :debug`.
  - [ ] Worker launcher enabled: `config :foreman_server, :worker_launcher, enabled: true`.
  - [ ] RuntimeInfo override preserved: any secret-bearing fields (e.g. `FOREMAN_GITHUB_WEBHOOK_SECRET`) are NOT set in `dev.exs` — they remain the responsibility of `RuntimeInfo` as the existing comment states.
- [ ] **TRD-023** Config/test.exs | 1h | [satisfies REQ-014] | Validates: AC-014-2 | AC: Given `config/test.exs` is absent, when tests run, then test environment uses an appropriate test adapter (memory EventStore) and test-specific configuration
  - [ ] **Ground truth:** `packages/foreman_server/config/test.exs` already exists with `event_store_adapter: :term`, `event_log_path`/`project_store_path`, scheduler `auto_tick: false`. This task ADDS Phoenix.Diagnostics/Logster toggles and adapter overrides; existing fields retained.
  - [ ] `import Config` at top.
  - [ ] Test EventStore: `config :foreman_server, EventStore, adapter: :term, event_log_path: System.tmp_dir!() |> Path.join("foreman_test_eventstore")` (preserve existing path).
  - [ ] Test Repo: `config :foreman_server, ForemanServer.Repo, database: nil` (preserve existing nil).
  - [ ] `config :foreman_server, :overwatch, enabled: false`.
  - [ ] `config :foreman_server, :phoenix, diagnostics: false`.
  - [ ] `config :foreman_server, :logster, capture: false`.
  - [ ] `worker_launcher_enabled: false` (keep existing setting; verify `config :foreman_server, :worker_launcher, enabled: false`).
- [ ] **TRD-024** Config/prod.exs | 2h | [satisfies REQ-014] | Validates: AC-014-3 | AC: Given `config/prod.exs` is absent, when application starts in prod mode, then production configuration is loadable; secrets sourced from secrets manager (Vault, AWS SM) in prod
  - [ ] **Ground truth:** `packages/foreman_server/config/prod.exs` is currently a 4-line stub. This task fills it in with secrets-manager-backed configuration.
  - [ ] `import Config` at top.
  - [ ] EventStore URL from environment or secrets manager: `config :foreman_server, EventStore, url: System.fetch_env!("FOREMAN_EVENTSTORE_URL")` (or `Config.provider` resolver for Vault/AWS SM at evaluation time).
  - [ ] Repo URL via `Config.provider` runtime resolver: `config :foreman_server, ForemanServer.Repo, url: {:system, "FOREMAN_DATABASE_URL"}`.
  - [ ] `config :foreman_server, ForemanServerWeb.Endpoint, server: true, debug_errors: false, cache_static_manifest: "priv/static/cache_manifest.json"`.
  - [ ] Secrets from `System.fetch_env!/1` (e.g. `FOREMAN_GITHUB_WEBHOOK_SECRET`) or `Config.provider` for Vault/AWS SM; missing required secret raises on startup.
  - [ ] No plaintext secrets in this file. Document the variable contract in a top-of-file comment.
  - [ ] `** Security**`: production must source secrets from Vault, AWS Secrets Manager, or equivalent secrets manager — env vars only in dev/test.
- [ ] **TRD-025** Workflow YAML templates | 3h | [satisfies REQ-015] | Validates: AC-015-1, AC-015-2 | AC: Given `priv/defaults/workflows/` is absent, when `foreman init` runs, then the 6 standard workflow templates are installed; if bundled copy is unavailable, a fallback download from remote source is attempted; given a workflow template is missing a required phase, when interpreter loads it, then it fails fast with clear error
  - [ ] **Ground truth:** `packages/foreman_server/priv/defaults/workflows/` already ships 6 templates (`bug.yaml`, `default.yaml`, `epic.yaml`, `feature.yaml`, `smoke.yaml`, `task.yaml`). `foreman_server/workflow_interpreter.ex` already has `load_file/1`, `load_yaml/1`, `compile/1`, `start_run/3`, `execute_phase/3` — but no `load!/1` that raises on missing required phase, and no `WorkflowTemplate.Installer`. This task ADDS the installer + interpreter guards without replacing existing templates.
  - [ ] Existing 6 templates retained verbatim; verify each YAML is parseable by `workflow_interpreter.ex`.
  - [ ] Create `foreman_server/workflow_template/installer.ex` (`ForemanServer.WorkflowTemplate.Installer`): `install/1` copies bundled templates to `~/.foreman/workflows/`; `fetch_remote/1` falls back to a remote source via `Application.get_env(:foreman_server, :workflow_remote_url, "https://example.com/workflows.tar.gz")`.
  - [ ] Add `Workflow.Interpreter.load!/1` in `workflow_interpreter.ex` that raises `ArgumentError` with the missing phase name when a required phase is absent in the template; existing `load_file/1` (returns `{:error, ...}`) is preserved.
  - [ ] `foreman init` calls `WorkflowTemplate.Installer.install/1` on first run; idempotent — no-op when destination templates match bundled copies.

---

### PR 6: Debug Views + Operations Helpers
**Shippable State:** LiveView debug pages show real-time run/phase/worker state; operators can inspect and manipulate run state via CommandRouter-backed commands.

- [ ] **TRD-026** LiveView debug pages | 5h | [satisfies REQ-018] | Validates: AC-018-1 | AC: Given `debug_views.ex` is absent, when application runs in dev mode, then LiveView provides real-time interactive debug pages for run/phase/worker state diagnostics; LiveView is required (not optional)
  - [ ] **Ground truth:** main has `foreman_server/debug_views.ex` — a plain top-level module (509 lines) with helper functions for textual debug rendering. There is NO `packages/foreman_server_web/` Phoenix package on disk and NO Phoenix LiveView currently. This task ships the Phoenix package and LiveView modules; the existing `debug_views.ex` is preserved (now a "non-LiveView" fallback renderer) at the same path.
  - [ ] Create the new Phoenix package `packages/foreman_server_web/` with `mix.exs`, `lib/foreman_server_web.ex`, `lib/foreman_server_web/endpoint.ex`.
  - [ ] Create `packages/foreman_server_web/live/debug/run_live.ex` (`ForemanServerWeb.Debug.RunLive`): mounts at `/debug/runs`.
  - [ ] Create `packages/foreman_server_web/live/debug/phase_live.ex` (`ForemanServerWeb.Debug.PhaseLive`): mounts at `/debug/phases`.
  - [ ] Create `packages/foreman_server_web/live/debug/worker_live.ex` (`ForemanServerWeb.Debug.WorkerLive`): mounts at `/debug/workers`.
  - [ ] Phoenix Presence for real-time updates: `run_live.ex` subscribes to `Phoenix.PubSub` topic `"run:#{run_id}"` and re-renders on every `Run*` event.
  - [ ] Existing `ForemanServer.DebugViews` (plain module) is preserved at `debug_views.ex` as a textual fallback renderer — used by `cli debug` callers.
  - [ ] Routes guarded by `if config_env() == :dev, do: live(...), else: redirect(...)`.
- [x] **TRD-027** Operations helpers | 3h | [satisfies REQ-019] | Validates: AC-019-1 | AC: Given `operations.ex` is absent, when an operator needs to inspect or manipulate run state, then operations helpers are available through `CommandRouter`-backed commands — not direct state manipulation
  - [x] **Ground truth:** `foreman_server/operations.ex` (`ForemanServer.Operations`, 261 lines) already exposes `doctor/0`, `metrics/0`, `metrics/2`. This task ADDS the `Operations.Inspect` and `Operations.Manual` sub-namespaces; the top-level functions are preserved.
  - [x] Add `ForemanServer.Operations.Inspect` namespace (`operations/inspect.ex`): `run_state/1` reads from `ProjectionStore.run/1`; `list_active_runs/0` reads `ProjectionStore.runs(filter: :active)`.
  - [x] Add `ForemanServer.Operations.Manual` namespace (`operations/manual.ex`): `mark_recovered/1` dispatches `RecoveryDetected` via `CommandRouter`; `force_complete/1` dispatches `CompleteRun` via `CommandRouter`.
  - [x] All operation paths route through `CommandRouter` — no direct state reads or writes; reads come from `ProjectionStore` only (events-on-write, projection-on-read).
  - [x] Existing `ForemanServer.Operations.doctor/0` and `metrics/0`/`metrics/2` retained unchanged.

---

### PR 7: Test Parity + NFR Implementation
**Shippable State:** All absent domain modules have corresponding test coverage; telemetry events fire on command dispatch and aggregate rehydration; hard run limit (100 per project) is enforced at the aggregate level.
- [ ] **TRD-040** Telemetry event emission | 3h | [satisfies REQ-023] | Validates: AC-023-1, AC-023-2 | AC: Given a command is dispatched through `CommandRouter`, when the command is processed, then `[:foreman, :command, :dispatch]` telemetry event is emitted with `duration_ms`, `append_latency_ms`, `status`, and `aggregate_id`; given an aggregate `Actor` restarts and completes rehydration via `Aggregate.load/2`, when rehydration finishes, then `[:foreman, :aggregate, :rehydrated]` telemetry event is emitted with `event_count`; `[:foreman, :run, :stuck]` fires when stuck run detected; `[:foreman, :worker, :heartbeat]` and `[:foreman, :worker, :exit]` fire on worker lifecycle transitions
  - [ ] **Ground truth:** main has neither telemetry emission in `command_router.ex`/`aggregate.ex` (TRD-040 is the first request), nor the worker-lifecycle telemetry hooks. This task is genuinely new telemetry instrumentation in EXISTING modules — no module deletion.
  - [ ] In `command_router.ex`, wrap each `CommandRouter.dispatch/1` call site with `:telemetry.span/3` (`[:foreman, :command, :dispatch]`) — measurements: `duration_ms`, `append_latency_ms`, `status`, `aggregate_id`.
  - [ ] In `foreman_server/aggregate/actor.ex` (Aggregate.Actor), after `Aggregate.load/2` completes in `init/1`, emit `:telemetry.execute([:foreman, :aggregate, :rehydrated], %{event_count: count})`.
  - [ ] In `foreman_server/stuck_detector.ex` (TRD-020), add `:telemetry.execute([:foreman, :run, :stuck], %{run_id: run_id})` next to the existing `RunFlaggedStuck` emit.
  - [ ] In `foreman_server/overwatch/tracker.ex` (TRD-011), emit `:telemetry.execute([:foreman, :worker, :heartbeat], %{worker_id: ..., run_id: ...})` on each heartbeat; emit `[:foreman, :worker, :exit], %{worker_id: ..., reason: ...}` on worker exit.
  - [ ] All events follow OpenTelemetry semantic conventions where applicable.
- [ ] **TRD-041** Event store durability + scale limit enforcement | 3h | [satisfies REQ-021, REQ-022] | Validates: AC-021-1, AC-021-2, AC-021-3, AC-022-1, AC-022-2 | AC: Given Postgres is initialized, when the database is created, then `data_checksums = on` and `wal_level = replica` are enabled; given a project has 100 active runs, when `StartRun` is dispatched, then `:run_limit_exceeded` is returned before `RunStarted` is appended; given a stream gap is detected, when projected count differs from expected, then `StreamGapDetected` event surfaces an alert and `CommandRouter` refuses any further appends to the affected stream until the gap is resolved
  - [ ] **Ground truth:** main has neither Postgres-init durability toggles, nor a stream-gap detector, nor a project-level run-limit check. The 100-active-runs-per-project limit does not exist on main. This task ADDS the Postgres init script plus the two runtime guards; existing modules untouched.
  - [ ] **Note on durability toggles:** PostgreSQL 16 cannot enable `data_checksums` as a GUC (`ALTER SYSTEM SET data_checksums` is rejected). Checksums must be enabled at cluster initialization via the compose `POSTGRES_INITDB_ARGS: --data-checksums`. `wal_level` is set at runtime by `priv/repo/init.sql` via `ALTER SYSTEM SET wal_level = replica`. Existing named volumes must be re-initialized (`devbox run db:reset`) before the checksum setting takes effect. Verify with `SHOW data_checksums; SHOW wal_level;`.
  - [ ] Add a Postgres init script under `packages/foreman_server/priv/repo/init.sql` that runs `ALTER SYSTEM SET wal_level = replica`; the script is referenced by the dev/test compose `DATABASE_URL` boot path (mounted under `/docker-entrypoint-initdb.d`).
  - [ ] **Run limit (REQ-022):** `CommandRouter` coordinates `run.start` through the **project-level owner** (introduce `ForemanServer.Aggregates.ProjectRunLimit`, callback aggregate with one stream per `project_id`). State tracks `active_run_ids` (a `MapSet` of `run_id`s, NOT a bare integer — duplicates must not leak or double-release slots). `ProjectRunLimit.handle_command/2` for `run.start` adds the `run_id` to the set and rejects with `:run_limit_exceeded` when `MapSet.size(active_run_ids) >= 100` BEFORE emitting `ProjectRunStarted`. Coordinator emits the canonical `RunStarted` to the `run:<run_id>` stream on success and compensates (releases the slot) if the run-stream append fails. On `run.complete`/`run.fail`/`run.cancel` the coordinator releases the slot by emitting `ProjectRunCompleted`. The Run aggregate remains untouched on this path.
  - [ ] `StreamGapDetector` (`foreman_server/stream_gap_detector.ex`, `GenServer`, periodic scan): queries `ProjectionStore.projects(stream_version)`; compares to `EventStore.stream_version(stream_id)` for every active stream; emit `StreamGapDetected` on mismatch.
  - [ ] `CommandRouter.handle/1` consults the `StreamGapDetector` (`GenServer.call(StreamGapDetector, {:check, stream_id})`) BEFORE each `EventStore.append_to_stream`; refuses with `{:error, :stream_gap}` until the gap is resolved (`:resolve` call).
  - [ ] Architecture test `event_store_enforcement_test.exs` is extended to assert that the new code paths route through `CommandRouter.handle/1` (the run-limit coordinator, the stream-gap guard, and the canonical `RunStarted` append) and never call `EventStore.append/1` directly from outside `CommandRouter`/`EventStore` itself.
- [ ] **TRD-011-TEST** Overwatch test coverage | 4h | [verifies TRD-011] [depends: TRD-011, TRD-012] [satisfies REQ-020, REQ-001, REQ-002] | Validates: AC-001-1–AC-001-5, AC-002-1, AC-002-2, AC-020-2, AC-020-5 | Implementation AC: Given worker lifecycle events are emitted, when `Overwatch` is tested in isolation, then `WorkerHeartbeat` and `WorkerExited` events are routed through `CommandRouter` and the run projection reflects the correct state; AC1 (supervised actor) and AC2 (idempotency) tests pass
  - [ ] Test: `track_worker/5` → `WorkerStarted` event appended
  - [ ] Test: heartbeat timeout (60s) → `WorkerUnresponsive` event
  - [ ] Test: crash loop (3 restarts/5 min) → `WorkerCrashed` + run paused
  - [ ] Test: worker restart → no duplicate work (command dedup)
  - [ ] Test: orphan worker → slot released
  - [ ] AC1: supervised actor survives restart (link to `ac1_aggregate_actor_test.exs`)
  - [ ] AC2: idempotent duplicate command (link to `ac2_duplicate_out_of_order_test.exs`)

- [ ] **TRD-013-TEST** Worker environment isolation test | 2h | [verifies TRD-013] [depends: TRD-013] [satisfies REQ-003] | Validates: AC-003-1, AC-003-2 | Implementation AC: Given a worker is launched, when it starts, then it receives the complete environment map from the project's registered configuration; given config changes while worker is running, when a new worker is launched, then new config values take effect; mid-run config changes do not apply without restart
  - [ ] Test: `WorkerEnvironment.build_env_map/1` returns a complete map for a registered project
  - [ ] Test: env map contains no leakage from other workers
  - [ ] Test: changed project config takes effect on next worker launch for same run

- [ ] **TRD-019-TEST** Recovery scanner + stuck-run test coverage | 3h | [verifies TRD-019, TRD-020, TRD-021] [depends: TRD-019, TRD-020, TRD-021] [satisfies REQ-011, REQ-012, REQ-020] | Validates: AC-011-1–AC-011-4, AC-012-1, AC-020-3, AC-020-5 | Implementation AC: Given recovery scanner runs on startup, when interrupted runs are detected, then `RecoveryDetected` events are emitted through `CommandRouter` and runs resume idempotently; stuck run (15 min inactive) surfaces `RunFlaggedStuck` and telemetry
  - [ ] Test: startup scan → `RunRecoveryEvent` for interrupted run
  - [ ] Test: duplicate recovery dispatch → idempotent (existing AC2 covers this)
  - [ ] Test: `detect_unconfirmed_intents/0` → stale intent re-dispatched
  - [ ] Test: stuck run (15 min inactive) → `RunFlaggedStuck` event + `[:foreman, :run, :stuck]` telemetry
  - [ ] Test: fire-and-track — intent recorded, worker confirms, no fire lost on scheduler crash
  - [ ] Expand existing `recovery_test.exs`

- [x] **TRD-009-TEST** Run aggregate test coverage | 4h | [verifies TRD-009] [depends: TRD-009] [satisfies REQ-004, REQ-020] | Validates: AC-004-1–AC-004-4 | Implementation AC: Given `CompleteRun` on a terminal run, when dispatched, then `RunAlreadyCompleted` event appended and state unchanged; given run aggregate restarts, when `Aggregate.load/2` called, then correct terminal/non-terminal state restored; AC1 and AC2 tests green
  - [x] Test: `StartRun` → initial state `{:active, terminal?: false}`
  - [x] Test: `CompleteRun` on active run → `RunCompleted`, `terminal?: true`
  - [x] Test: `CompleteRun` on already-completed run → `RunAlreadyCompleted`, state unchanged
  - [x] Test: stream replay → correct terminal/non-terminal state
  - [x] Test: optimistic concurrency conflict → `{:error, :wrong_expected_version}`

- [x] **TRD-008-TEST** Phase aggregate test coverage | 3h | [verifies TRD-008] [depends: TRD-008] [satisfies REQ-005, REQ-020] | Validates: AC-005-1–AC-005-3 | Implementation AC: Given two `CompletePhase` commands race, when the second append uses the wrong expected version, then append fails with concurrency conflict and the actor retries with the correct version
  - [x] Test: `StartPhase` → `PhaseStarted`, state transitions to active
  - [x] Test: `CompletePhase` → `PhaseCompleted`, state terminal
  - [x] Test: concurrent `CompletePhase` → concurrency conflict → retry
  - [x] Test: `FailPhase`, `SkipPhase` transitions

- [ ] **TRD-010-TEST** BoardItemStateMachine test coverage | 2h | [verifies TRD-010] [depends: TRD-010] [satisfies REQ-006, REQ-020] | Validates: AC-006-1, AC-006-2 | Implementation AC: Given invalid status transition (e.g., `closed` → `in_progress`), when the command is dispatched, then `{:error, :invalid_transition}` returned
  - [ ] Test: valid transitions: backlog → in_progress → in_review → done
  - [ ] Test: invalid transition → `{:error, :invalid_transition}`
  - [ ] Test: terminal state (done) rejects further transitions

- [ ] **TRD-033-TEST** Unified ingestion + external trigger test coverage | 3h | [verifies TRD-001, TRD-006, TRD-014, TRD-015] [depends: TRD-001, TRD-006, TRD-014, TRD-015] [satisfies REQ-007, REQ-008, REQ-020] | Validates: AC-007-1–AC-007-4, AC-008-1, AC-008-2 | Implementation AC: Given duplicate ingestion event arrives, when the dedupe window is checked, then the duplicate is rejected and delivery status tracked; given pull-based poll is configured, when external system cannot push, then the poller periodically fetches pending triggers
  - [ ] Test: attach-bridge webhook → normalized `InboxItem` → deduplicated
  - [ ] Test: integration ingestion webhook → routed through `Inbox.Poller`
  - [ ] Test: migration import → `CommandRouter` → `MigrationImportStarted`
  - [ ] Test: dedupe hit → `InboxItemDeduped`, no re-processing
  - [ ] Test: `TriggerPoller` periodic fetch
  - [ ] Test: trigger webhook delivery status tracked

- [ ] **TRD-034-TEST** PR lifecycle test coverage | 3h | [verifies TRD-016, TRD-017] [depends: TRD-016, TRD-017] [satisfies REQ-009, REQ-010, REQ-020] | Validates: AC-009-1–AC-009-3, AC-010-1, AC-010-2 | Implementation AC: Given run is pending merge and PR status is not `open` and not `merged`, then the PR gate actively blocks run progression; polling fallback reconciles PR state every 5 minutes
  - [ ] Test: `PrAssociated` event appended on PR URL provided
  - [ ] Test: GitHub webhook → `PrStateChanged` → projection updated
  - [ ] Test: polling fallback reconciles PR state every 5 minutes
  - [ ] Test: PR not open/merged → `PrGate.check/1` returns `{:error, :pr_not_acceptable}`
  - [ ] Test: `PrGate` blocks run from transitioning to merge-pending

- [ ] **TRD-035-TEST** VCS adapter test coverage | 2h | [verifies TRD-018] [depends: TRD-018] [satisfies REQ-013, REQ-020] | Validates: AC-013-1–AC-013-3 | Implementation AC: Given VCS operation fails transiently, when retried, then 3 retries with exponential backoff occur; non-transient failures are not retried; events are emitted through `CommandRouter`
  - [ ] Test: transient failure → 3 retries with exponential backoff
  - [ ] Test: non-transient failure → no retry, `VcsOperationFailed`
  - [ ] Test: success → `VcsOperationCompleted`
  - [ ] Test: `VcsOperationStarted` event emitted before operation

- [x] **TRD-036-TEST** Project infrastructure test coverage | 3h | [verifies TRD-002, TRD-003, TRD-004, TRD-005] [depends: TRD-002, TRD-003, TRD-004, TRD-005] [satisfies REQ-016, REQ-020] | Validates: AC-016-1–AC-016-3 | Implementation AC: Given `ProjectRegistry` is implemented, when a project process registers, then `ProjectRegistry` maintains the name-to-pid mapping and `ProjectSupervisor` restarts crashed processes; project config is persisted via event store and read via `ProjectionStore`
  - [x] Test: project registered → `ProjectRegistered` event appended
  - [x] Test: project process crash → `ProjectSupervisor` restarts it
  - [x] Test: `ProjectRegistry` lookup returns correct pid
  - [x] Test: project config persisted via event store, read via `ProjectionStore`

- [ ] **TRD-037-TEST** Config parity test coverage | 2h | [verifies TRD-022, TRD-023, TRD-024] [depends: TRD-022, TRD-023, TRD-024] [satisfies REQ-014, REQ-020] | Validates: AC-014-1–AC-014-3 | Implementation AC: Given dev, test, and prod configs exist, when the application starts in each environment, then the correct configuration is loaded; in prod, secrets are sourced from a secrets manager
  - [ ] Test: dev config loads without errors
  - [ ] Test: test config uses memory EventStore adapter
  - [ ] Test: prod config uses `Config.provider` for secrets manager
  - [ ] Test: missing required secret raises on startup

- [ ] **TRD-007-TEST** PlanningFlow test coverage | 2h | [verifies TRD-007] [depends: TRD-007] [satisfies REQ-017] | Validates: AC-017-1, AC-017-2 | Implementation AC: Given `plan.prd` or `plan.trd` command is dispatched, when `PlanningFlow` processes it, then `PlanningFlowStarted` event is appended; trace events append through the existing aggregate infrastructure
  - [ ] Test: `plan.prd` command → `PlanningFlowStarted` event appended
  - [ ] Test: trace events append through aggregate infrastructure
  - [ ] Test: `plan.trd` command → same routing

- [ ] **TRD-025-TEST** Workflow template test coverage | 2h | [verifies TRD-025] [depends: TRD-025] [satisfies REQ-015] | Validates: AC-015-1, AC-015-2 | Implementation AC: Given `priv/defaults/workflows/` is absent, when `foreman init` runs, then 6 standard workflow templates are installed from the bundle; if the bundled copy is unavailable, a fallback download is attempted; given a template is missing a required phase, when the interpreter loads it, then it raises with a clear error
  - [ ] Test: `foreman init` installs 6 templates from bundle
  - [ ] Test: bundle unavailable → fallback download attempted
  - [ ] Test: missing required phase → `Workflow.Interpreter.load!/1` raises

- [ ] **TRD-026-TEST** LiveView debug pages test coverage | 2h | [verifies TRD-026] [depends: TRD-026] [satisfies REQ-018] | Validates: AC-018-1 | Implementation AC: Given `debug_views.ex` is absent, when the application runs in dev mode, then LiveView provides real-time interactive debug pages; Phoenix Presence updates are reflected in the UI within 1 second
  - [ ] Test: `/debug/runs` page renders active run state
  - [ ] Test: `/debug/phases` page renders phase state
  - [ ] Test: `/debug/workers` page reflects worker liveness
  - [ ] Test: Phoenix Presence updates appear within 1 second

- [ ] **TRD-027-TEST** Operations helpers test coverage | 2h | [verifies TRD-027] [depends: TRD-027] [satisfies REQ-019] | Validates: AC-019-1 | Implementation AC: Given `operations.ex` is absent, when an operator uses operations helpers, then all operations route through `CommandRouter` — no direct state reads or writes
  - [ ] Test: `Operations.Inspect.run_state/1` reads from `ProjectionStore`
  - [ ] Test: `Operations.Manual.mark_recovered/1` dispatches `RecoveryDetected` through `CommandRouter`
  - [ ] Test: `Operations.Manual.force_complete/1` dispatches `CompleteRun` through `CommandRouter`
  - [ ] Test: `Operations.Inspect.list_active_runs/0` returns list from `ProjectionStore`

- [ ] **TRD-040-TEST** Telemetry events test | 3h | [verifies TRD-040] [depends: TRD-040] [satisfies REQ-023] | Validates: AC-023-1, AC-023-2 | Implementation AC: Given a command is dispatched, when processed, then `[:foreman, :command, :dispatch]` telemetry event is emitted with `duration_ms`, `append_latency_ms`, `status`; given an aggregate actor restarts and rehydrates, when rehydration completes, then `[:foreman, :aggregate, :rehydrated]` event is emitted with `event_count`
  - [ ] Test: `[:foreman, :command, :dispatch]` emitted on command dispatch with correct fields
  - [ ] Test: `[:foreman, :aggregate, :rehydrated]` emitted after actor restart with `event_count`
  - [ ] Test: `[:foreman, :run, :stuck]` emitted when stuck run detected
  - [ ] Test: `[:foreman, :worker, :heartbeat]` and `[:foreman, :worker, :exit]` emitted on worker lifecycle events

- [ ] **TRD-041-TEST** Event store durability + scale limits test | 3h | [verifies TRD-041] [depends: TRD-041] [satisfies REQ-021, REQ-022] | Validates: AC-021-1, AC-021-2, AC-021-3, AC-022-1, AC-022-2 | Implementation AC: Given Postgres is initialized, when the database is created, then `data_checksums = on` and `wal_level = replica` are enabled; given silent data loss occurs and gap is detected, when the gap is detected, then `StreamGapDetected` event surfaces an alert and further appends to the affected stream are blocked until the gap is resolved; given a project has 100 active runs, when `StartRun` is dispatched, then the aggregate returns `:run_limit_exceeded` before any event is appended
  - [ ] Test: Postgres init includes `data_checksums = on` (setup script or migration)
  - [ ] Test: `StreamGapDetected` event surfaces alert when projected count < expected
  - [ ] Test: gap blocks further appends to affected stream (raises or returns error)
  - [ ] Test: 100th active run → `StartRun` rejected with `:run_limit_exceeded` before any event appended
  - [ ] Test: limit enforced at aggregate level (checked in `handle_command`, not in caller)
---
## Team Configuration

> **Live agent registry (verified against main at scaffold time):**
> - `packages/local/agents/planner.yaml` — TRD sequencing, architecture review, dependency coordination, final approval
> - `packages/local/agents/worker.yaml` — backend, CLI, testing, docs, integration, QA support
> - `packages/local/agents/reviewer.yaml` — correctness, maintainability, security, test coverage, traceability
> - No marketplace.json, no `.claude/router-rules.json` exist on main; no other agent YAMLs.
>
> **Role mapping:** TRD's 7 fallback role names collapse to the 3 live agents. Builder handles every task (impl + test) — no separate frontend/infrastructure/release/qa-orchestrator agents exist. `qa` role omitted (optional per workflow); reviewer's `owns` includes the QA gate.

```yaml
team:
  roles:
    - name: lead
      agent: planner
      owns: [task-selection, architecture-review, dependency-coordination, final-approval]
    - name: builder
      agent: worker
      owns: [implementation, test-execution, integration, docs, frontend, infrastructure, observability, vcs]
    - name: reviewer
      agent: reviewer
      owns: [pull-request-review, architecture-gate, quality-sign-off, traceability-check]
```


## Sprint Planning

> **Informational only.** Groups tasks by calendar sprint for time-boxing. Implementers use the Master Task List (above) as the authoritative task reference — implement-trd-beads parses the `### PR N:` sections, not this section.

### Sprint 1: Foundation
**Goal:** Project registry, store, supervisor, and shared inbox schema land. No downstream work is blocked after this sprint.

- TRD-001 — SharedInbox schema
- TRD-002 — ProjectRegistry
- TRD-003 — ProjectSupervisor
- TRD-004 — ProjectStore
- TRD-005 — Project aggregate
- TRD-006 — Integration ingestion
- TRD-007 — PlanningFlow aggregate


### Sprint 2: Core Aggregates
**Goal:** Run and Phase aggregates ship; board item state transitions enforced.

- TRD-008 — Phase aggregate
- TRD-009 — Run aggregate
- TRD-010 — BoardItemStateMachine

### Sprint 3: Worker Runtime
**Goal:** Overwatch rewrite ships; workers supervised and recoverable.

- TRD-011 — Overwatch worker runtime
- TRD-012 — Crash loop detection
- TRD-013 — Worker environment isolation


### Sprint 4: Ingestion + PR Lifecycle + Recovery
**Goal:** All external integrations — ingestion, PR sync, recovery — ship together.

- TRD-014 — Attach-bridge adapter
- TRD-015 — Trigger poller
- TRD-016 — PR association
- TRD-017 — PR monitor + gate
- TRD-018 — VCS adapter
- TRD-019 — Recovery scanner expansion
- TRD-020 — Stuck detector
- TRD-021 — Scheduler runtime


### Sprint 5: Config + Templates
**Goal:** Application starts correctly in all three environments; workflow templates bundled.

- TRD-022 — Config/dev.exs
- TRD-023 — Config/test.exs
- TRD-024 — Config/prod.exs
- TRD-025 — Workflow templates


### Sprint 6: Debug + Ops
**Goal:** LiveView debug pages and operations helpers ship.

- TRD-026 — LiveView debug pages
- TRD-027 — Operations helpers

### Sprint 7: Test Parity + NFRs
**Goal:** All 17 test parity tasks implemented; telemetry and scale limits enforced.

**Implementation tasks:**
- TRD-040 — Telemetry event emission
- TRD-041 — Event store durability + scale limit enforcement

**Test tasks:** TRD-011-TEST, TRD-013-TEST, TRD-019-TEST, TRD-009-TEST, TRD-008-TEST, TRD-010-TEST, TRD-033-TEST, TRD-034-TEST, TRD-035-TEST, TRD-036-TEST, TRD-037-TEST, TRD-007-TEST, TRD-025-TEST, TRD-026-TEST, TRD-027-TEST, TRD-040-TEST, TRD-041-TEST

---

## Acceptance Criteria Traceability

| REQ | Description | Priority | Implementation Tasks | Test Tasks |
|---|---|---|---|---|
| REQ-001 | Worker runtime (fresh rewrite) | Must | TRD-011 | TRD-011-TEST |
| REQ-002 | Crash loop detection | Must | TRD-012 | TRD-011-TEST |
| REQ-003 | Worker environment isolation | Should | TRD-013 | TRD-013-TEST |
| REQ-004 | Run state-machine aggregate | Must | TRD-009 | TRD-009-TEST |
| REQ-005 | Phase state-machine aggregate | Must | TRD-008 | TRD-008-TEST |
| REQ-006 | Board item state machine | Must | TRD-010 | TRD-010-TEST |
| REQ-007 | Unified ingestion (consolidate 3 paths) | Must | TRD-001 (schema), TRD-006, TRD-014 | TRD-033-TEST |
| REQ-008 | External trigger ingestion | Should | TRD-001 (schema), TRD-015 | TRD-033-TEST |
| REQ-009 | PR association + GitHub webhook sync | Must | TRD-016, TRD-017 | TRD-034-TEST |
| REQ-010 | PR gate enforcement | Should | TRD-017 | TRD-034-TEST |
| REQ-011 | Recovery scanner + fire-and-track scheduler | Must | TRD-019, TRD-021 | TRD-019-TEST |
| REQ-012 | Stuck-run detection | Should | TRD-020 | TRD-019-TEST |
| REQ-013 | VCS adapter abstraction | Must | TRD-018 | TRD-035-TEST |
| REQ-014 | Environment configuration parity | Must | TRD-022, TRD-023, TRD-024 | TRD-037-TEST |
| REQ-015 | Workflow template parity | Should | TRD-025 | TRD-025-TEST |
| REQ-016 | Project registry, store, supervisor | Must | TRD-002, TRD-003, TRD-004, TRD-005 | TRD-036-TEST |
| REQ-017 | Planning flow coordinator | Should | TRD-007 | TRD-007-TEST |
| REQ-018 | LiveView debug pages | Should | TRD-026 | TRD-026-TEST |
| REQ-019 | Operations helpers | Should | TRD-027 | TRD-027-TEST |
| REQ-020 | Test suite parity (35 files; 17 tracked test tasks) | Must | all TRD-*-TEST implementation files | N/A (meta requirement — see Sprint 7) |
| REQ-021 | Event store durability + gap detection | Must | TRD-041 | TRD-041-TEST |
| REQ-022 | Scale limit enforcement | Must | TRD-041 | TRD-041-TEST |
| REQ-023 | Observability (telemetry) | Could | TRD-040 | TRD-040-TEST |

---

## Quality Requirements

### Security
- Secrets in prod: `Vault`, `AWS Secrets Manager`, or equivalent. Env vars only in dev/test.
- Worker processes are isolated — no environment leakage between workers (REQ-003).
- No direct event store access outside `CommandRouter` — enforced by architecture test.

### Performance
- Run limit: 100 concurrent active runs per project — enforced at aggregate level (REQ-022).
- Stuck-run detection: 15-minute threshold (REQ-012).
- PR polling fallback: 5-minute interval (REQ-009 AC-009-3).
- VCS retry: 3× exponential backoff for transient failures only (REQ-013 AC-013-2).

### Testing Standards
- All 17 test parity tasks implemented (REQ-020).
- AC1 (supervised actor) and AC2 (idempotency) tests must remain green (AC-020-5).
- Architecture test `event_store_enforcement_test.exs` expanded to cover new modules.

### Durability
- Postgres `data_checksums = on`, `wal_level = replica` (REQ-021).
- Silent data loss: gap detection + alert + append block (AC-021-3).
- Crash loop detection: 3 restarts within 5 minutes → run paused (REQ-002).

---

## Design Readiness Scorecard

| Dimension | Score (1–5) | Notes |
|---|---|---|
| Architecture completeness | 4 | All implementation tasks mapped (29 impl + 17 test tasks); interfaces defined; data flows specified; cycle in REQ-007/008 resolved via shared schema |
| Task coverage | 4 | Every non-meta REQ has ≥1 implementation task + test task; REQ-020 (meta) covered by the 17 tracked test tasks |
| Dependency clarity | 4 | Dependency graph is acyclic; cycle broken; critical path identified; PR boundaries respect dependency order |
| Estimate confidence | 4 | Estimates range 1–8h; no individual task >8h (all within threshold); similar tasks have consistent estimates |

**Overall: 4.0 — PASS**

### Architecture Issues Identified and Resolved

1. **REQ-007/REQ-008 cycle**: The PRD shows mutual dependency. Resolution: TRD-001 (SharedInbox schema) is the common dependency — both ingestion and external trigger polling depend on it, not on each other. The cycle is broken at the schema layer.

2. **BoardItemStateMachine depends on Phase**: BoardItem transitions may involve phase context. Resolution: Both Phase and BoardItemStateMachine are in PR2; Phase task is ordered before BoardItemStateMachine — Phase ships first.


### Dependency Issues

- **Critical path depth**: TRD-001 (2h) → TRD-008 (5h) → TRD-009 (6h) → TRD-011 (8h) → TRD-019 (4h) → TRD-020 (2h). Total: 27h of sequential work on critical path across 5 sprints.

### Testability Issues

- **AC-021-3** ("system alerts operators and prevents further appends to the affected stream until the gap is resolved"): This is a manual operational procedure, not a unit-testable assertion. Recommend: test the alert emission and append-block at the unit level; end-to-end gap-resolve procedure is verified by integration test or runbook.

---

*Generated: 2026-07-29 | Document ID: TRD-2026-7b4a3944 | Source PRD: PRD-2026-7b4a3944 (v1.0.1) | Design Readiness: 4.0 PASS*
