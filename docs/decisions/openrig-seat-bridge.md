# Decision: OpenRig seats dispatch through a seat credential; Foreman keeps the merge gate

Status: accepted (2026-12-03). The operator may veto this in review. It records the design and
what the seat-bridge week showed; the formal grading is in
[`phase-1-trustworthy-pr-delivery-exit.md`](phase-1-trustworthy-pr-delivery-exit.md)
(AC-006-1, graded pass, with its limits kept open there). This page adds no commands, events,
routes, flags or config keys.

## Context

[OpenRig](https://openrig.dev) runs long-lived agent "seats" (a lead, a builder, a reviewer) in tmux.
Foreman runs and governs units of work: it executes a workflow in a worktree, opens a PR,
collects evidence (checks, findings, risk), and lets only the human operator approve and merge,
bound to the PR's exact head commit. The split of responsibility:

- Seats decide what to work on and dispatch it. They start work, watch it, and report.
- Foreman does the run and enforces the merge gate.
- The operator holds approve and merge.

OpenRig owns the persistent agents above; Foreman stays the run, PR and merge governance layer.
Foreman's workflow engine is not grown to compete with OpenRig's, and the merge gate is not
moved into OpenRig.

## Decision: who can do what

| Actor | Can | Cannot |
|---|---|---|
| Seat | create a task (not auto-approved), cancel a run, request PR fixes (`run.pr.fix_ci`, `run.pr.address_comments`, `run.pr.resolve_conflicts`), read | approve a task, approve-merge, merge, waive evidence |
| Operator | everything, including approve, approve-merge at a head SHA, merge, waive evidence | n/a |
| Foreman | run the workflow, open the PR, refuse a merge that does not match the approved head or lacks passing evidence, resolve the PR base from the checkout the run was cut from | guess a base branch |

Enforcement is two bearer tokens (PR #998). The operator token is `FOREMAN_API_OPERATOR_TOKEN`. The seat
token is `FOREMAN_API_SEAT_TOKEN`, accepted only in the `Authorization` header and refused on
`/mcp` and the dashboard. `CommandGateway` derives a typed caller from the token presented; a
seat asking for a command outside its allowed set gets HTTP 403 `role_forbidden`.

The claim is "no seat-held credential can reach merge", not "no agent can merge": a process
running as the same user can still read a token left in a shared environment or file. A PR-fix
cannot weaken the gate, because it moves the PR head and so voids head-pinned approvals and
waivers.

## The flow

1. The operator names a bead. The lead seat reads its guidance and a `foreman-delivery` skill,
   then runs `foreman run submit ... --auto-approve=false` with the seat token. The task waits.
2. The operator runs `foreman task approve <bead>`; Foreman starts the run.
3. The run executes, opens a PR, and Foreman records checks and risk.
4. The seat reports from Foreman's own records (PR url, head SHA, eligibility reasons).
5. The operator runs `run approve-merge` at the live head SHA, then `run merge`. A push after
   approval, or a wrong SHA, voids or refuses the merge.

```mermaid
flowchart LR
  subgraph OR["OpenRig rig foreman@ (3 seats)"]
    LEAD["orch-lead (codex)"]; BUILD["dev-build (claude-code)"]; REVIEW["dev-review (codex)"]
    SKILL["foreman-delivery skill + CULTURE.md"]
  end
  WRAP["foreman-seat wrapper: reads the seat token file (mode 600) at call time"]
  subgraph FM["Foreman server"]
    API["/api: caller typed by token"]; ES[("event store + projections")]
    ENG["execution engine: workflow runs in a worktree"]
    MON["PR monitor: polls GitHub checks"]; GATE["merge gate: checks + review findings + risk"]
  end
  AGENT["agent worker (pi) in a git worktree"]; GH["GitHub PR + required checks"]
  OP(["Operator: operator token"])
  LEAD & BUILD & REVIEW --> SKILL --> WRAP -->|seat token| API
  OP -->|operator token| API
  API --> ES; API --> ENG --> AGENT
  AGENT --> GH; ENG --> GH
  GH --> MON --> GATE; ES --> GATE; GATE -.->|eligible| OP
```

The seat-side artifacts (the `foreman-team` rig spec, its guidance, and the `foreman-delivery`
skill) are OpenRig-native files, kept as an example bundle in
[`ops/openrig/foreman-team/`](../../ops/openrig/foreman-team/) (rig spec example, `CULTURE.md`,
the skill, the `foreman-seat` wrapper and a seat-gate verification script).

## What the week showed

Run once, by one operator, against a private scratch GitHub repository with a real pi agent, one
Codex lead seat, and nine real PRs.

- Every forbidden path was refused with the seat token (credential matrix from a shell, on
  `/api/commands`, the CLI and `/mcp`); a request with no credential is refused with 401 on both `/api` and `/mcp`.
- A real seat dispatched real runs; the operator kept approve and merge; the seat's report
  matched Foreman's own record.
- A wrong head SHA was refused (`head_sha_mismatch`); a push after approval was refused
  (`:pr_not_acceptable`) and a push voided a waiver.
- The PR base followed the registered checkout (a `release/x` checkout gave a PR on `release/x`);
  a detached HEAD failed at phase 0 with `{:run_base_branch_unresolvable, ...}` and opened no PR.
- A fresh seat occupant, re-instructed with the same bead id and task text, found the existing
  run and did not resubmit; the server refused a forced duplicate with `already_exists`. Given
  only a bead id and task text, the seat derived the dispatch command from the skill.

Decision recorded for the week: keep Foreman as the governance layer under OpenRig seats.

## What the real-work test found (2026-12-04)

The same bridge, run on this repository with a real bead (`foreman-vbfmo.13`, a docs note). The
seat leg was not exercised: the lead seat's model endpoint was down, so the operator dispatched
with the operator token. Everything after dispatch ran as designed: base resolution, checks,
gate, operator approval at the head SHA, merge.

Defects it exposed:

- A required check read `missing` until the PR monitor polled; the monitor is opt-in
  (`FOREMAN_PR_MONITOR_ENABLED=true`) and makes its first poll five minutes after the server starts.
- A review phase whose provider turn failed wrote a 0-byte report and was recorded completed, so
  the gate read `findings_absent` and `risk_high`. Fixed: an empty or missing `REVIEW*` artifact
  now fails the phase, and a misspelled or inline risk-judgement/findings marker is named as
  malformed instead of absent (#1007). pi's `auto_retry_end` (retries exhausted) now fails the
  run, and a cancelled retry cancels it (#1009).
- The cause of the empty provider reply is not established. A global pi extension reported it
  after one empty retry; its own log is the only record (see `docs/lessons/run-logs-known-issues.md`).
- The re-run's review wrote valid findings and judgement blocks with each marker inline on one
  line, which the parser reads as absent; the operator waived `findings_absent,risk_high` after
  reading the PR, then approved and merged (#1008).

Open, filed as beads: a finished CLI-submitted run never closes its bead and a retry needs a new
work id (`foreman-5tsto`); a failed pi attempt omitted from the final `agent_end` messages still
completes the run (`foreman-5e6gd`); whether a marker may start a line with JSON after it
(`foreman-dcz9o`).

## What is not shown, and the known limits

- The 403 was not exercised from inside the rig: the in-rig seat declined the forbidden steps by
  its own rules and never sent them. The gateway refusal is evidenced by the shell matrix.
- Not exercised: the agent-authored review artifact probe (G-04), conversation-preserving seat
  restart, more than one repository, seat runtime, or week.
- Used on scratch PRs and recorded as caveats: gate-off merges, waived findings, and a fix agent
  run unsandboxed on the host (the docker PR-fix sandbox has no pi credentials).
- A same-user process can read a token; the coordinator still dispatches `project.repo.add`,
  `schedule.create` and `project.resume` as operator; "none can weaken the gate's own settings"
  has no test of its own.
- Defects found, not part of the criterion: `gh` 2.106 prints a hint to stderr when `AGENT`,
  `CLAUDECODE` or `OMPCODE` is set and Foreman merges stderr into stdout when parsing `gh` JSON;
  a required check can read `missing` for a minute or two after a push.
- The scratch-repository week's event store and per-run session artifacts were deleted at cleanup,
  so the record is the transcribed notes (the Phase 1 record says the same of the scratch repository and its PRs).
- The seat skill and the rig spec are published as an example bundle in `ops/openrig/foreman-team/`; a seat dispatching on a real repository has not been shown (see the real-work test above).
