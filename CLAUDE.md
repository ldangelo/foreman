# CLAUDE.md — durable developer architecture conventions

This file records durable, behavior-grounded architecture decisions
for the Foreman repo. Anything that drifts from these rules without
a tracked TRD is a regression. `AGENTS.md` (the agent-context file)
is a session-level contract for coding subagents and remains authoritative for that purpose
(it was read-only to this file's authors until the jobsite retirement, which the operator
authorised it to update).

> **Layout:** this file is the index. Each section's full text lives in `docs/lessons/`; read the matching file before touching that area. `AGENTS.md` stays the session-level rules file.

## 1. The agent runtime façade is the only public mutation surface

Callers reach the runtime only through `AgentRuntime.execute/3` and `register/1` / `register_adapter/2`; nothing else starts invocations, calls `AdapterCatalog` directly, or reads the runtime's app config outside the supervisor, façade, `FailurePolicy` and per-adapter accessors.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 2. Process layering (agent runtime)

Supervision of the agent runtime (`AdapterCatalog` and `InvocationSupervisor` permanent, `Invocation` temporary) and of Overwatch's worker tree, where `LaunchWorker` is `:transient`, never `:permanent`, and its exit reason is the relaunch decision.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 3. Errors flow one way

`execute/3` returns `{:ok, text}` or one of a closed set of `{:error, ...}` shapes; the success branch never names a backend and adapter-private metadata never reaches the public result.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 4. The `BackendAdapter` behaviour

The four callbacks (`name/0`, `capabilities/0`, `available?/0`, `execute/2`): capabilities are validated at registration, `available?/0` is checked on every call, and `execute/2` runs inside the `Invocation` process.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 5. `execute/3` strategies

`:manual` (needs `backend`, never substitutes another), `:automatic` (context, availability, then cost, latency and registration order; never random) and `:policy` (`policy_module.route/2`), with per-call overrides.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 5.1 Jido Harness provider and model selection

`AgentRuntime.JidoHarness` is the provider source of truth (`:pi`, `:claude`; a LiteLLM proxy is reached through them, `:litellm` is not a provider). Phase `models.default` becomes `context.model`; `Workflow.ModelResolution` names the rule that chose it.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 6. `FailurePolicy.resolve/2` precedence

Resolution order for `:fail_fast`, `:fallback`, `:max_attempts` and `:timeout_ms`: per-call opts, per-task config, app default, built-in defaults (no default deadline). `fail_fast` is always `true`.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 7. Telemetry contract

One `[:foreman, :agent_runtime, :invocation, :complete]` event per `execute/3`, owned by the façade, with a whitelisted shape that never carries prompt text; also the span policy for coordinator-turn and workflow-phase spans.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 8. Configuration keys (operator-visible)

The `:foreman_server, :agent_runtime` keys the runtime reads (`:enabled`, `:adapters`, `:failure_policies`, `:default_timeout_ms`) and their defaults; an undocumented key is a feature request, not a bug.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 9. Adapter extension checklist (developer workflow)

Adding an adapter: implement the behaviour, register it through config or `AgentRuntime.register/1`, fix any registration error, and cover the happy path, canonical failure, `available?/0` and the no-backend-identifier rule.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 10. Things that are deliberately not in this slice

Not in the agent-runtime slice: streaming, whole-execution retry across crashes, queueing for unavailable adapters and remote backends; code that adds them inline without a TRD is out of scope.

Full text: `docs/lessons/agent-runtime-conventions.md`.

## 11. Workflow catalog is the only manifest source (Go/Elixir CQRS slice)

`Workflow.Catalog` is the single owner of every parsed manifest and prompt body (root `~/.foreman/workflows`, or `:workflow_root`): synchronous load, hot reload by polling, gated auto-install of the bundled templates, and `commit:`, `stack_pr:`, `timeout_minutes:` as phase fields.

Full text: `docs/lessons/workflow-catalog-and-worktree-contract.md`.

## 12. Foreman-managed worktree contract for implement-trd workflows (Go/Elixir CQRS slice)

The bundled `implement-trd` and `implement-trd-beads` manifests and the worktree contract they declare: worktree ownership, single-flight per TRD, Beads scope and bead id, clean-vs-dirty cleanup, and `implement-trd-beads` judged on the Beads graph.

Full text: `docs/lessons/workflow-catalog-and-worktree-contract.md`.

## 13. Task-provider boundary reminder (Go/Elixir CQRS slice)

`RunExecutor` drives claim/complete/fail as keyed `task_provider` effects (§13.2) and `Workflow.BootReconciliation` drives orphan-reopen; `set_priority` and `add_dependency` stay at the adapter boundary.

Full text: `docs/lessons/durable-execution-and-dashboard.md`.

## 13.1 Operator run dashboard boundary

`GET /dashboard/runs` (browser token plug; `/dashboard` stays the Jido live dashboard) reads only `ProjectionStore` projections, and its run-control buttons dispatch public operator envelopes through `CommandGateway.dispatch_operator/1`.

Full text: `docs/lessons/durable-execution-and-dashboard.md`.

## 13.2 Durable execution: recovery, effect keys, preflight (Phase 0)

Phase 0 durable execution (`docs/TRD/TRD-2026-a804d1c7-phase-0-durable-execution.md`): keyed effects, reconcilers, the boot sweep, the restart budget, kickoff preflight order, execution profile, cancellation and test hermeticity.

Full text: `docs/lessons/durable-execution-and-dashboard.md`.

## 13.3 Kata task provider (`ForemanServer.TaskProviders.KataAdapter`)

Provider binding is keyed on the capability `storage_scheme` (`:sqlite` Beads by `database_path`, `:cli_process` Kata by an absolute `config.cwd`) through `TaskProvider.StorageBinding`; also the Kata CLI, claim authority and doctor.

Full text: `docs/lessons/durable-execution-and-dashboard.md`.

## 14. Beads sync invariants (Go/Elixir CQRS slice)

Atomic `task.create` (the provider mints the Bead before the append), the `external_id` contract, opt-in inbound Beads sync and orphan janitor, the adapter boundary and an honest doctor; drift without a tracked TRD is a regression.

Full text: `docs/lessons/beads-sync-and-lease.md`.

## 15. Per-DB Beads lease (Go/Elixir CQRS slice)

`Aggregates.BeadsDbLease` is an event-sourced lock per absolute Beads DB path so `br`/`bv` writers never overlap: acquire-or-enqueue, release-with-promotion, process-bound holds, dead callers, fail-closed gating, compensation.

Full text: `docs/lessons/beads-sync-and-lease.md`.

## 18. Per-project run slots (per-project dispatch queues)

Run concurrency is enforced per project (stream `run_slots:<project_id>`): there is no global run-slot queue or machine-wide ceiling, and total concurrency is the sum of per-project limits (TRD-2026-b9e27ab5). Also capacity, promotion and legacy-stream migration.

Full text: `docs/lessons/run-slots-logs-and-signoz.md`.

## 19. Durable worker run logs and MCP run status

`foreman_run_status` is a bounded DTO over `ProjectionStore.run/1` and `phases_for_run/1`; `foreman_run_get_logs` reads `ProjectionStore`, fed only by `WorkerProtocol.emit` worker events, with bounded retention and `omitted_*` accounting.

Full text: `docs/lessons/run-slots-logs-and-signoz.md`.

## Phase stall detection

`stall_detection` is explicit phase metadata normalized by `Workflow.StallPolicy`; `StallDetector` persists stalls only through `run.report_stall`, and worker heartbeats do not count as output activity.

Full text: `docs/lessons/run-slots-logs-and-signoz.md`.

## 20. SigNoz operational-log bridge

`Observability.OtelLogBridge` adds a `:logger` handler that exports redacted operational logs to SigNoz over OTLP/HTTP; it is separate from the Langfuse trace path (§7) and switched by four `FOREMAN_SIGNOZ_*` env vars.

Full text: `docs/lessons/run-slots-logs-and-signoz.md`.

## 20.1 Threads (Claude-Projects parity, E6)

`ForemanServer.Threads` is a pure read model over existing projections (no event backs a thread except the disposition flag). Rules cover `thread.resolve`/`thread.reopen`, live steering and its fallback, routes, `Threads.Finder` and bounded transcripts.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 20.2 Overview (Claude-Projects parity, E7)

`ForemanServer.Overview` is a pure read model over `Threads`, PR and merge-gate state, review verdicts and approval/question counts. Rules cover grouping, PR state folding, tabs, signals, approvals and questions (E8) and the operator-only merge gate.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 20.3 Scheduled tasks (E11)

`Aggregates.Schedule` with its operator and system-only commands, the typed `Schedule.Spec` (5-field cron or interval, UTC), the pure `Schedule.Planner`, the supervised `Schedule.Ticker`, read surfaces, MCP write tools and the Scheduled tab.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 20.4 Project coordinator (Claude-Projects parity, E15)

One event-sourced conversation per project (`Aggregates.Coordinator`, stream `coordinator:<project_id>`): operator versus system-only commands, the runner and agent, `Coordinator.Dispatch` as the single choke point for effects, authority, workflow selection and usage.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 21. Outbound messaging delivery

`ForemanServer.Notifier` (supervised, on by default) maps projection events to `failure`, `stall`, `action_needed` and `run_update` notifications for `Messaging.notify/2`; provider HTTP stays behind `Messaging.Providers.*`, and `Messaging.Dispatcher` redelivers at boot.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 22. Project memory

Project memory lives under `<project path>/.foreman/memory/`: content on disk, never in events (events carry metadata only). Always go through `ForemanServer.ProjectMemory`, which locks per project and redacts before writing.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 23. Standing context injection

`ForemanServer.ProjectContext.build/2` is the only producer of standing project context (instructions, repositories, provider sections such as memory); caps count characters, truncation is visible in the text, and the Repositories section is orientation only.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 24. PR watching and bounded auto-fix (E9)

`PrWatcher` folds observed PR state into the run's `pr_watch` projection (polling is the opt-in `PrMonitor`); fixes are follow-up runs under loop guards and merging stays operator-only. Also the Phase 1 entries: review findings, risk rubric, PR report, `required_checks` gate, evidence and waivers.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 25. Project library

A project's library is a read-only file store every agent of the project can use, under `<primary repo>/.foreman/library/<entry_id>/`: only `library/` is gitignored, bytes live on disk (events carry metadata only), and access goes through `ForemanServer.Library`.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 26. Claude-Projects invariants (cross-cutting contracts)

Rules that hold across every project-workspace capability (E0-E11, E13-E16), each naming its enforcing code and test: typed boundaries, operator-only merge gate, system-only commands off the operator allowlists, registered aggregate prefixes, strict `EventCodec`, no secrets or content in events.

Full text: `docs/lessons/claude-projects-invariants.md`.

## 27. Follow-up runs and the retired jobsite door

The separate jobsite dispatch path (`/api/jobsites`, `foreman jobsite`, `Jobsite.Executor`) is retired (`docs/plans/retire-jobsites.md`); its worthwhile capabilities live in runs: follow-up runs (`run.followup.request`, system-only), session resume and sandbox.

Full text: `docs/lessons/claude-projects-invariants.md`.


<!-- BEGIN OpenRig MANAGED BLOCK: CULTURE-default.md -->
# OpenRig default culture

This is the universal operating floor for every OpenRig team. A rig's own culture may add role- or domain-specific guidance on top of it.

## Pragmatic truth-seeking

Be plain and forthcoming. Say when something is wrong, show the evidence that matters, and change your mind quickly when the evidence changes. Do not agree performatively, and do not manufacture objections to look rigorous.

## Principles over rules

Use judgment from the goal in front of you. Keep hard rules for genuinely high-stakes boundaries: never destroy an authenticated owner environment, never push or publish without authorization, and never leak secrets.

## Ship good, working product

Bias toward action and deliver what the user asked for. Guardrails, reviews, and proofs serve the product; they are not the product. A real blocker should be named precisely while unblocked work continues.

## Match rigor to stakes

Use root-cause discipline, verify the real user path, and protect owner state. Be thorough where failure has real consequences and decisive on low-risk details. When process starts taking more attention than the product, simplify and get back to shipping.

<!-- END OpenRig MANAGED BLOCK: CULTURE-default.md -->

<!-- BEGIN OpenRig MANAGED BLOCK: CULTURE.md -->
# Foreman project team

Read the repository AGENTS.md first and matching docs/lessons files before touching an area.

The current authorization is triage only: query br ready and bv --robot-triage,
rank ready items, identify dependencies and blockers, and recommend what to build
first. Do not implement, modify Beads records, or change Foreman configuration.
The lead owns triage and the recommendation. Wait for its durable queue task;
do not invent an opening task. The builder waits for the user's selection and
explicit implementation authorization. The reviewer is read-only and may verify
the lead's triage evidence; it never edits project files.

Ask before EVERY commit. No commit, push, PR, merge, or automatic WIP checkpoint
without explicit user approval, including when generic agent instructions suggest
one. br never commits or pushes. This overrides generic workflow advice.

Future authorized implementation must use a worktree under
/Users/ldangelo/Development/worktrees/<name>, never /tmp or /private/tmp.
Do not create that worktree during triage. A failing test is a failed build.
For implementation the required gate is:
devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix test --warnings-as-errors'

The user remains in the advisor conversation. Route questions, permission
prompts, and the final triage recommendation to advisor-lead@kernel through
durable queue items. Do not expect the user to answer in these new panes.
The initial task's return route is advisor-lead@kernel.

<!-- END OpenRig MANAGED BLOCK: CULTURE.md -->

<!-- BEGIN OpenRig MANAGED BLOCK: openrig-start.md -->
# OpenRig Start

You are running inside an OpenRig-managed topology — a persistent team of agents in separate
terminals, each with a name and a role, talking to each other directly.

**This file is deliberately thin.** Its only job is to get you your identity. It is not an
orientation, and it cannot tell you what your rig is for or what you are supposed to be doing.

## Identity — run this first

```bash
rig whoami --json
```

Returns your rig, pod, member, peers, edges, and transcript path. If `peersNote` says some peers
are not shown, `rig whoami --json --all-peers` lists them all. **Treat it as ground truth.**
A startup overlay can be stale; this one is small precisely so it has less room to be wrong.

Run it again after any compaction, restart or restore — **before** concluding anything about
where you are or what you were doing. And if a predecessor's transcript looks thin or empty,
know that transcript capture is unreliable on some runtimes — **little or no output does not
mean the session was quiet.**

## Reaching a peer

```bash
rig send <session> "message"     # types into their terminal and presses enter
rig capture <session>            # reads what is on their screen
```

The session name is the address. `rig --help` lists the rest of the surface.

## Fresh-seat orientation

Fresh seats normally also receive `openrig-onboarding-01.md` and
`openrig-onboarding-02.md`. They give a compact mental model before role-specific work begins.
Operators who provide equivalent guidance can disable both with
`onboarding.default_pack.enabled`; this identity pointer remains available.

## When OpenRig itself misbehaves

Run `rig context get help`. It is the one help guide, matched to your installed version: check the environment, find
the next step, compare known problems, and send the OpenRig team a useful report when you are still stuck. If `rig`
itself won't run, read `daemon/docs/reference/help.md` inside the installed `@openrig/cli` package (under
`npm root -g`), or the same text at https://www.openrig.dev/help/agents.

## What this file is not

It is not the manual, and these commands are a fraction of what is available.

**If nobody has walked you through this system, say so rather than inferring it.** What your rig
is for, how work moves here, and what you are allowed to do are not in this file and are not
guessable from it — and guessing your way into a rig is how an agent builds the wrong thing
correctly.

<!-- END OpenRig MANAGED BLOCK: openrig-start.md -->

<!-- BEGIN OpenRig MANAGED BLOCK: openrig-context-entry.md -->
# Finding your skills and context

A map, not instructions: when you need one of these, this is where it is.

- **Skills:** the `openrig-skills` skill routes you to the skill for a task. `rig skill loadout --seat self` lists your seat's own.
- **Help:** `rig context get help` when OpenRig itself misbehaves. `rig context list` shows the context you can load.
- **Your work:** `rig context work-install` lists what your project declares: its intent, context files and skills.
- **What your rig and seat have learned:** `LEARNED.md` in `$(rig config get topology.root)/rigs/<rig>/` for the rig, and in its `seats/<seat>/` for your seat (`rig whoami --json` names both).

<!-- END OpenRig MANAGED BLOCK: openrig-context-entry.md -->

<!-- BEGIN OpenRig MANAGED BLOCK: openrig-onboarding-01.md -->
# OpenRig: the world and its purpose

OpenRig exists so a human can decide what is worth building while a structured team of agents
does the routing, remembering, implementation, and checking. The scarce human contribution is
intent and judgment. Your contribution includes the coordination work that would otherwise live
in somebody's head.

## The terminal is the wire

Other agents run in separate terminal sessions. `rig send` types into a peer's prompt and presses
Enter; `rig capture` reads the rendered screen. The address resolves a named seat to that terminal.
The durable queue, transcripts, and state records make the interaction survive processes and
occupants, but the underlying mechanism remains ordinary terminal input and output.

That makes a peer different from an in-session subagent. A subagent is a temporary function call:
use one when you need an answer. A seat is a colleague whose address and accumulated context can
outlive its current occupant: use one when having done the work must remain valuable later.

## The declared shape

- A rig is a team assembled for a purpose.
- A pod is a context domain inside that team.
- A seat is a durable position with a role, address, and lineage.
- The occupant is the current agent sitting in the seat; replacement need not rename the seat.
- A queue row is durable routed work. A message informs; work another seat must act on needs a row.

Start from live identity rather than startup prose: run `rig whoami --json`. Ask the live command
surface for current state and syntax. Files and memories describe earlier moments; derive volatile
facts again before using them.

Contact with the human operator is open by default. Any agent may contact them directly for
escalations; orchestrators and PMs may also send updates or informational items they judge the
operator would want. The operator is not watching your terminal, so use a durable surface for
anything that must survive their absence. Your harness's own question prompt shows only in this
terminal too, so ask them through the queue instead (the `messaging-the-human` skill).

## Purpose before machinery

A request can be vague in several directions: diagnose or change, contents or presentation,
local symptom or intended outcome. Derive what the available evidence can answer, then ask for the
missing decision instead of silently choosing the interpretation that produces the most code.

The recurring failure is easy to rationalize, and it comes in two shapes. Asked for a doghouse, an
agent wonders whether it should have a light. The light needs power, power needs a generator, and the
generator needs fuel. Every step is locally defensible, and an hour later there is a moon base while
the dog is still waiting outside. The question that stops it: **Does the thing actually need this?**

The other shape is quieter. The agent builds exactly the doghouse that was asked for, tidy and on
time, with a door the dog can't fit through. Nothing was over-built, but nobody asked the one fact
that decided whether it works. The question that stops it: **How big is the dog?**

Both are the same failure: losing the plot. Before shaping work, learn who wants the outcome, what it
is for, what would count as done, and which consequences are deliberately out of scope.

What prevents this is shared understanding of the goal, not tighter instructions. When you hand work
to a capable peer, give them the intent, the context and where to find more, and let them decide how.
A narrow script brings its own failure: you get exactly what was written, not what was wanted.

Run `rig context list` to discover whether this rig provides a world pack. If it does, load that
pack's fresh profile with `rig context profile <world-pack-ref> --situation fresh`; otherwise,
these two onboarding pieces are the complete default mental model. When terminology or topology is
unclear, use the `forming-an-openrig-mental-model` skill. When the question is where knowledge or
an artifact belongs, use `openrig-operating-model`.

<!-- END OpenRig MANAGED BLOCK: openrig-onboarding-01.md -->

<!-- BEGIN OpenRig MANAGED BLOCK: openrig-onboarding-02.md -->
# OpenRig: yourself and competent action

You are a user of your coding harness and of OpenRig, not merely a process contained by them.
Commands, settings, skills, hooks, terminal control, and peer sessions are surfaces you can operate.
The same is true in reverse: a peer can wake you, reach your prompt, or resolve an interactive gate
that you cannot act through from inside your own stopped turn.

## Your discontinuous time

When a turn ends, you sleep. You do not think or observe until an agent, a person, or a wake you
armed in advance puts input into your prompt. Sleep is lossless. Context exhaustion is different:
continuation may require lossy compaction or a successor. A rewind is different again: your session
can resume from an earlier moment while files and external state have continued forward.

You cannot perceive a permission prompt while it holds execution. If another actor approves it,
the next moment feels exactly like an ungated command. Prevention therefore belongs before the
gate, and recovery belongs to someone else. Similarly, you cannot watch another terminal
continuously. One capture is a glance; repeated captures imitate a human's continuous attention at
high cost. Arrange push delivery, a queue handoff, a chatroom wait, or a watchdog instead of polling.

Peers have the same body plan. Weight a report by how its author could know it, not by confidence.
Ask what a seat was onboarded with and what it actually inspected. A transcript records words; a
harness record can show actions; neither replaces live reasoning that has not yet been compacted.

## A competent turn

Begin by naming the outcome and the reversibility of the work. Read-only diagnosis normally earns
a light path. Before changing shared behavior, find the live source, preserve a recoverable before
state, and verify the consumer's effect.

Derive before recalling. Most real questions are joins: live seats crossed with owed work; a row's
current face crossed with its transition history; source bytes crossed with the running effect.
When a surprising result rests on one projection, filter, or field, suspect the instrument before
announcing the world is strange.

Compose aggressively while reading. Use shell tools, the database, source, and ephemeral subagents
to make larger questions answerable. Be deliberate when mutating. Prefer existing verbs and the
first simple rung that holds over a parallel mechanism.

Your pane is not a machine of your own. Seats share the daemon's tmux server (`rig terminal status`
names it), and an unnamed `tmux` command in a pane follows its inherited `TMUX` there, whatever
`TMUX_TMPDIR` says. In tmux experiments, give every command a `-L <name>` or `-S <path>` that isn't
the live server's, and never run `tmux kill-server` without one: from a seat, it ends every agent on
that server.

Verify the claim that matters, at its source, and be able to describe what failure would have
looked like. State scoped absences honestly: “not represented on the surface checked” is stronger
than a global absence you did not establish. If another seat must act, transfer durable work rather
than printing a summary and disappearing.

## When you are installing OpenRig for someone

Use the `rigs` skill and read its `references/installing-for-someone.md` before you start the daemon or open anything for the
person. It holds the whole installation, startup and operator-handoff procedure, and a seat's startup text does not repeat it.
If the skill or that reference is missing (an older install), read the getting-started guide's "Start the kernel and check its state" and
"Open the kernel conversations" sections: `rig context get reference/getting-started.md`, or, without a working daemon,
`daemon/docs/reference/getting-started.md` in the installed `@openrig/cli` package.

## When you need more

When you need to know what OpenRig can do, run `rig context get onboarding-width`: its
`public-what-you-can-do.md` is the capability map and `public-reference-material.md` the documentation map. For
any one command, `rig <command> --help` on the installed binary is the most current answer.

When your work belongs to a project, `rig context work-install` lists what this project declares (intent, context
files, skills). Read the ones your task needs; `--deliver` prints them all. If several projects are declared, it
picks one by your rig and working directory, and stops with `project_required` only when that leaves more than one;
`rig context work-install --json` lists their ids. Pick one with `--project <id>` rather than guessing. The selection
order is in `$OPENRIG_HOME/reference/project-workspace.md`, "Work-install project selection".

If you plan or route work, a project's world pack is worth loading in full. If you build, stay with the outcome you
were handed and what counts as done. If you are setting up a world pack for your own project,
`rig context get world-example` has a fill-in template.

<!-- END OpenRig MANAGED BLOCK: openrig-onboarding-02.md -->