# Foreman User Guide

This guide explains how to use Foreman day to day. For exact flags and
command syntax, see the [CLI Reference](./cli-reference.md).

## Overview

Foreman orchestrates AI coding agents against a repository through
isolated git worktrees, with an event-sourced Elixir/Phoenix backend as
the single source of truth. It has two runtime pieces:

| Component | Technology | Role |
|-----------|------------|------|
| `foreman` CLI | Go | Thin HTTP client: posts commands to `/api/commands`, reads projections from `/api/*`. Holds no state of its own. |
| Foreman server (`foreman_server`) | Elixir/OTP + Phoenix | Owns everything: event store, CQRS aggregates, projections, the scheduler, worktree/VCS operations, agent dispatch, PR reconciliation, MCP server. |

There is no separate Node CLI or Node worker process. Agents run
**in-process** inside the Elixir server via `ForemanServer.AgentRuntime`
and the vendored `Jido.Harness` package (see
[Agent runtime and Jido Harness](#7-agent-runtime-and-jido-harness)
below).

**Event sourcing:** every state transition is a domain event appended to
`foreman_events`. Projections (task/run/project/queue read models) are
rebuilt from that log and are what `GET /api/*` endpoints and `foreman
project|run get|list` read.

### Task and run lifecycle, at a glance

```text
task.create ──▶ task.approve ──▶ (RunAdmission) ──▶ run dispatched
   open           ready                                in_progress
                                                            │
                                          TaskExecutionCompleted/Failed
                                                            │
                                                      closed | failed
```

A task can be tracker-backed (a Beads/TaskProvider issue drives its
approval and completion callbacks) or **ad-hoc** — a task carrying only a
free-text `prompt`, with no tracker issue at all. Both go through the
same `task.create` → `task.approve` path; see
[Ad-hoc task dispatch](#3-ad-hoc-task-dispatch-unified-with-the-task-path).

Once a run is admitted, its workflow's phases run in the order the
workflow YAML defines. Bundled workflow manifests live in
`packages/foreman_server/priv/defaults/workflows/*.yaml`:
`assess`, `discover`, `fix`, `implement`, `implement-trd`,
`implement-trd-beads`, `plan`, `prd`, `release`, `trd`, `verify`. A
workflow name is a server-side manifest selector, validated by
`Catalog.load/1` at dispatch time — there is no client-side allowlist.
The catalog root defaults to `~/.foreman/workflows` and is overridable
via `config :foreman_server, :workflow_root`.
PR creation is not phase-driven; see
[AutoPR](#pr-creation-and-merge-reconciliation) below.

Each run executes in **one** git worktree, isolating one agent's edits from your
main checkout and from every other concurrent run. Unless the workflow says
otherwise, the worktree is provisioned by the run's first phase at
`~/.foreman/worktrees/<project-id>/<task-id>/<run-id>/workspace` on branch
`foreman/<task-id>/<run-id>` — both path and branch include
`<task-id>/<run-id>` so retries stay unique and easy to navigate; a `worktree:` block may change the path
and branch or switch provisioning off entirely (see below). Every
phase reads an earlier phase's documents as ordinary files. Foreman commits
whatever each phase produced at the phase boundary, so the run branch
accumulates the whole pipeline and is what AutoPR proposes.

The worktree is configured by a **workflow-level** `worktree:` block, declared at
the top of the manifest beside `name:` and `phases:` — not on a phase. A run has
exactly one worktree, so a phase has nothing to decide about it:

```yaml
name: prd
worktree:
  enabled: true            # false opts the whole workflow out
  branch: foreman/{task_id}/{run_id} # {task_id} and {run_id} are placeholders
  path: workspace          # leaf dir under ~/.foreman/worktrees/<project>/<task>/<run>/
  cleanup: never           # never | always | on_success
phases:
  - name: create-prd
    command: "/skill:create-prd"
```

`cleanup` decides when the directory is reclaimed: `never` (the default) keeps
it, `always` reclaims on success and on failure, and `on_success` reclaims only
on success so a failed run's checkout survives for inspection. The default is
`never` because the worktree is the checkout AutoPR pushes from.
`foreman run remove --id <run-id>` reclaims it (and the local branch) whenever
you no longer need it.

Reclaiming never uses `--force`: a worktree that still holds uncommitted or
untracked files is **kept**, never destroyed. When that happens the run records
`RunWorktreeRetained` and the run projection (`GET /api/runs/:id`, the
`ProjectionStore.run/1` read) lists it under `retained_worktrees`
(`repo_id`, `path`, `reason`), and the server logs a warning naming the same
path. The run's own status does not change (its work was already proposed).
Inspect or commit what is there, then `foreman run remove --id <run-id>`.

**Work written to the checkout instead of the worktree.** For a workflow with at
least one phase declaring `commit: true` (`fix`, `implement-trd`,
`implement-trd-beads`, `prd` and `review` do; `assess` does not), if the last
phase ends with no commit on the run's branch and a clean worktree, but the
project's own checkout gained or changed files since the run's first phase
started (a worker used the checkout's absolute path), the run **fails** with
`:checkout_written_instead_of_worktree`, naming the files. The comparison is
against the checkout's status when the run began, so edits already in progress
are not blamed, and Foreman's own writes (`.beads/`, `.foreman/.gitignore` and
`.foreman/sessions/`) are not counted, so a committing workflow whose agent only
writes project memory completes. It does not fire when the run committed anything, cannot see
writes that leave `git status` unchanged (ignored paths), checks only the
primary repository of a multi-repository run, and stays silent on a resumed
executor. A committing workflow whose agent legitimately changed nothing (a
review with no findings) while you edited the checkout in the same window is
indistinguishable from the real failure and is failed too; the reason lists the
files so you can judge.

`base` may pin the checkout to a specific ref. For `implement-trd` and
`implement-trd-beads` it must resolve to the ImplementationContext's frozen
`source_revision`, and Foreman fails the run if it does not; a declared `base`
and a task's `source_branch` are resolved locally and are never fetched. For
every other workflow the run is cut from the fetched `origin/<branch>` tip of
its recorded base branch — the branch the run's PR targets — so a shared
checkout nobody has pulled cannot produce a stale PR. Only that one branch is
fetched (120 s deadline), and fetches into one checkout run one at a time, so
runs started together do not fail each other on git's ref locks. Rehydrating a
run's existing worktree on resume and attaching a follow-up to it throw the base
away, so they skip the fetch. When
`origin` gives no tip, the run is cut from the LOCAL tip of the same branch —
never from the checkout's `HEAD`, which can be another branch than the PR
targets:

- A checkout with no `origin` remote (a supported shape) is cut from its local
  branch; this is logged at info and nothing is recorded.
- A remote that cannot be read (offline, authentication, timeout) or a fetch
  that fails is cut from the local branch too; it logs a warning and leaves a
  note in the run's inbox (`foreman_inbox_get`), because the base may be behind
  `origin/<branch>`. After a failed fetch a 30 s `git ls-remote` probe tells a
  remote that lacks the branch from one that cannot be read.

Three failures are typed and fail the run instead of guessing a base:
`origin_base_missing` (`origin` answers but does not carry the branch),
`local_base_branch_unresolvable` (the run had to be cut locally and the checkout
has no such local branch) and `run_base_branch_unresolvable` (the run recorded
no base branch and the checkout is on none, e.g. a detached `HEAD`).

Manifests are read by a small YAML-subset parser (not a full YAML library). A
mapping may be written in **block** style (indented `key: value` lines) or in
**flow** style (`worktree: {enabled: false, base: main}`); both load to the
same manifest and go through the same validation, so a flow-style `worktree:`
or `models:` block is never rejected merely for its style. Flow mappings may
hold quoted values and flow lists (`{to: [ops, dev]}`); a value that only looks
like one (`{{input.prompt}} --foreman`, `{run_id}`) stays a plain string. The
vocabulary is unchanged and closed — only the syntax is accepted both ways.

**An invalid manifest is refused, and the refusal is visible.** A manifest that
fails validation (an unknown `worktree:` key, a `claude` phase pinning a
`<provider>/<model>` model, unparsable YAML, ...) is never loaded, so nothing
can start it — but it no longer disappears:

- the server logs one warning per distinct file content
  (`Workflow manifest <path> is INVALID and was not loaded: <reason>`), not one
  per catalog poll;
- `foreman doctor` adds a `warn` row `workflow.<file>.yaml` carrying the reason
  (the summary `workflows` row only says whether anything loaded);
- the coordinator's workflow list shows a never-loaded manifest under
  `INVALID WORKFLOWS` ("they cannot be started") with the reason, and a thread
  it tries to start on that workflow is rejected with the reason instead of
  "unknown workflow";
- `foreman_workflow_list` returns `{workflows: [...], invalid: [{filename, path,
  stage, reason, serving_previous}]}`, and `foreman_workflow_get` answers
  `INVALID_MANIFEST` with the reason.

**A refused edit is not the same as a refused workflow.** If you edit a manifest
that was already loading and the edit is invalid, the catalog keeps serving the
last good version, so the workflow **still starts** — from its previous valid
manifest — and the edit has not taken effect until it validates. Every surface
says so instead of calling the workflow unstartable: the invalid entry carries
`serving_previous: true`; `foreman doctor` titles the row "the latest edit is
invalid; its previous valid version is still served"; the coordinator lists the
workflow normally, marked "runs its previous valid version", with the reason
under `REFUSED EDITS` (not under `INVALID WORKFLOWS`); and `foreman_workflow_get`
returns the served snapshot plus a typed `refused_edit` object rather than an
error.

## Local Development Environment

`direnv allow` loads Devbox and sources `.env` on entering the
repository. The real script catalog (see `devbox.json`; do not trust an
older list you've seen elsewhere):

```bash
# ONE-TIME:
devbox run setup            # copy .env, install mix deps

# DAILY:
devbox run up                # bring up the Langfuse/otel stack
devbox run server            # start the Phoenix server (foreground)
devbox run iex                # start with iex for interactivity
devbox run ps                 # show service status
devbox run logs                # tail otel-collector logs
devbox run logs:stack          # tail litellm-langfuse stack logs

# DATABASE:
devbox run db:migrate
devbox run db:reset
devbox run db:console

# TESTING:
devbox run test               # all tests
devbox run test:unit          # everything except :langfuse-tagged
devbox run test:langfuse       # only the OTel+Langfuse e2e path
devbox run -- sh scripts/e2e/multi_repo.sh   # live multi-repo e2e: real agent, scratch repos (see "Repositories")
devbox run -- bash scripts/e2e/claude_projects_flow.sh   # live Claude Projects acceptance (see "Running the live acceptance")
devbox run -- bash scripts/e2e/failure_injection.sh      # live failure injection: provider down, crashes, paused project

devbox run info                # command + status summary
devbox run env:list             # current env vars + endpoints
```

The dev Phoenix server listens on `http://127.0.0.1:4766`
(`packages/foreman_server/config/dev.exs`). The Go CLI also defaults to
`http://127.0.0.1:4766`; set `FOREMAN_API_URL` only when you need to
override that endpoint:

```bash
foreman project list
```

A browser may use `http://127.0.0.1:4766` or `http://localhost:4766`: the dev endpoint's `check_origin`
(`config/dev.exs`) accepts the LiveView socket from those two hosts only. Any other hostname (a LAN name,
a tunnel) loads the page but its socket is refused, and the console logs
`Could not check origin for Phoenix.Socket transport`; add that host to `check_origin` to use it.

### Running the live acceptance

Two scripts prove the Claude Projects flow against a **real, throwaway** server, the real Go CLI and a real
`pi` agent on `minimax/MiniMax-M2.7-highspeed` (no real notification endpoints; GitHub only for the opt-in stage below). Each prints one
`PASS` / `FAIL` / `UNVERIFIED` line per assertion and exits non-zero on any `FAIL`
(`0` all passed, `1` environment problem, `2` setup failed, `3` assertion failed).

```bash
devbox run -- bash scripts/e2e/claude_projects_flow.sh        # ~2 min: project, memory, library, bead -> thread,
                                                              # steer/stop/resolve, Overview, chat, three tasks in parallel, webhook, review archive
devbox run -- bash scripts/e2e/failure_injection.sh           # ~4 min: provider-down agent-crash coordinator-crash
devbox run -- bash scripts/e2e/failure_injection.sh server-crash   # server-crash port-closed cancel-strays shutdown-strays project-paused: run one scenario
```

Prerequisites: `pi` (authenticated for the model), `br`, `git`, `jq`, `curl`, `python3`, `psql` on `PATH` (use
`devbox run --`), the dev Postgres reachable (`E2E_PG_HOST/PORT/USER/PASSWORD`, default `localhost:55432`
`postgres/postgres`). Each script owns a private database (`foreman_e2e_claude_projects_<cp|fail>`), port
(`E2E_PORT`, first free from 4810 / 4830), scratch repo (git + local bare origin + its own `br` database) and work
dir under `<checkout>/tmp/e2e-claude-projects-<cp|fail>` (never `/tmp`; the server runs with a redirected `HOME`
and `FOREMAN_VFS_ALLOWED_ROOT`). It removes only that work dir, database and the PIDs it started; `E2E_KEEP=1`
leaves everything for a post-mortem (you then stop the printed server PID and drop the database yourself).
Other knobs: `E2E_MODEL`, `E2E_RUN_TIMEOUT`, `E2E_REVIEW=0` (skip the review-archive step), `E2E_TRANSCRIPT=<file>`,
`E2E_THREE_ONLY=1` (setup, step 1 and the three-task parallel step only) and `E2E_THREE_TASK_MAX_RUNS=1` (force one run at a
time for that step; its overlap assertion must then FAIL).
`E2E_GITHUB=1` is refused (the harness never creates a repository). The scripts use their own workflows pinned to
pi/minimax, not the bundled defaults.

**Failure evidence.** The scripts remove their work dir and drop their database when they exit, so a run that exits non-zero
or fails an assertion first keeps what a post-mortem needs, while its server is still up, in
`<checkout>/tmp/e2e-evidence/<name>-<UTC start time>-<pid>/` (`E2E_EVIDENCE_DIR`; outside the work dir and git-ignored):
`summary.txt` (exit status, the failed assertions, every run that did not complete with its `failure_reason`, the failure
events and the server log's errors and warnings), `server.log`, `notifications.jsonl`, `api/` (what the API answered for the
project, its threads, the Overview, the runs and each thread's projection, transcript and task), `events.jsonl` (every event
of the event store, decoded: the run, worktree, phase and worker stdout/stderr streams), `agent-sessions/` (pi's own session
files), `run-artifacts/`, `worktrees/` and `worktrees.txt`, `repo-beads/`, `repo.bundle` (every ref of the scratch repository: a
completed thread's branch lives there), `environment.txt` (load, disk, memory, the other
harness stacks alive, the database's connections and what `pi --list-models` answers then), `processes.txt` and `database.dump`
(`pg_dump -Fc`, `pg_restore` it into any Postgres). A passing run keeps nothing; `E2E_EVIDENCE=always` keeps it for a passing
run too (to compare it with a failing one) and `E2E_EVIDENCE=0` switches it off. `claude_projects_flow.sh` also stops waiting
for a thread that has sat in `failed` or `cancelled` for `E2E_FAILED_GRACE` seconds (default 20) instead of waiting out
`E2E_RUN_TIMEOUT`, and `E2E_FIRST_THREAD_ONLY=1` runs only setup and steps 1-3 (about 30 s): the loop for hunting an
intermittent failure of the first thread is
`for i in $(seq 20); do E2E_FIRST_THREAD_ONLY=1 devbox run -- bash scripts/e2e/claude_projects_flow.sh || break; done`
(one stack at a time; it stops at the first failing iteration and that iteration's evidence stays in `tmp/e2e-evidence/`).

**Real GitHub stage (opt-in).** `claude_projects_flow.sh` ends with stage 8, which drives a real PR when
`FOREMAN_E2E_GITHUB_REPO=<owner>/foreman-scratch-<suffix>` names an existing **private, non-archived** scratch
repository (the name pattern is enforced; seed it from `scripts/e2e/claude_projects/github-fixture/`, which has a tiny
app, unit tests and a `.github/workflows/ci.yml`). It needs `gh` authenticated with `repo` + `workflow` scope and
`cloudflared` (for the real webhook; `E2E_GH_TUNNEL=0` skips only that part). The stage opens a PR from a run, watches
real checks, registers a real webhook through a cloudflared quick tunnel (a bad signature must be 401), injects a
failing check (Waiting on you, then Fix CI), posts a review comment (Address comments), pushes a conflicting commit
to `main` (Resolve conflicts), force-pushes the branch, re-runs the check, and merges only through the operator
`approve-merge` (naming the PR head it reads from GitHub) + `merge` commands; it then restores the repo's `main`. Unset, it prints an explicit `SKIP` and counts
as `UNVERIFIED`. `E2E_GH_ONLY=1` runs only setup plus this stage (about 6 minutes). Evidence:
`docs/acceptance/github-live-run.md`.

The limitations listed next were written for the scripted flow alone; since then the Claude coordinator, thread, reviewer, in-flight approval and steering paths, and a real private GitHub repo (stage 8), were exercised live. The evidence index, the exact commands and the current verified-versus-unverified list are in `docs/acceptance/README.md`; the per-capability verdicts are in `docs/acceptance/parity-audit.md`.

**More real-GitHub stages (opt-in).** `scripts/e2e/github_live_extras.sh` (`FOREMAN_E2E_GITHUB_REPO`, same guarded scratch repo; modes `all | serve |
stage <name>... | stop`) covers what stage 8 leaves: the workspace Fix CI / Address comments / Resolve conflicts / Create PR buttons clicked in a
real browser (Playwright, `scripts/e2e/ui-a11y/pr_actions_live.mjs`; use `http://localhost:<port>`, the LiveView socket refuses `127.0.0.1`), the
`pr_auto_fix` policy off / on / bounded, what a push after `approve-merge` does, GitHub's refusal text for an operator merge, and (only with
`E2E_GH_ALLOW_PUBLIC=1`, after a whole-history content scan of every branch and PR ref, because branch protection needs a public repository on a free plan) merge under
branch protection (verified live 2026-10-26: the repository is public for about two minutes; GitHub locks it for a few seconds after each visibility change, which the harness
waits out, `E2E_GH_LOCK_SECS`, default 240; the scan's identity allowlist ran live, while its later rules, binary-blob rejection, fetching tags and every other ref class, annotated tag messages and taggers, and refs that are not commits, have only a local mutation proof, `scripts/e2e/claude_projects/github_scan_proof.sh`, and were not part of a live scan). The fixture carries `.coderabbit.yaml` and bead titles start with `e2e-skip` so an account-wide CodeRabbit stays silent.
Stage `claude_fix_ci` is the one stage that runs a REAL claude (haiku, workflow `claudeedit`, bead type `claude-e2e`, through a private
`HOME` that keeps only the operator's login): a failing check on the run's real PR, the Fix CI button, and then the fix thread must resume
THAT run's claude session (`PrFixStarted.resumed_session`, the follow-up run's `resume_session`, claude's own transcript grows,
the head moves and CI turns green); without a logged-in claude it is `UNVERIFIED`.
In a multi-repository run only a fix for the primary repository's PR resumes the run's agent session (it is bound to the primary's working directory); a fix for another repository's PR starts a fresh agent with the context in its prompt.
Evidence: `docs/acceptance/live-github-protection-ui-autofix.md`, `docs/acceptance/live-github-branch-protection.md`, `docs/acceptance/live-claude-prfix-resume.md`.

Known limitations: pi has no tool-permission or ask mechanism, so approve/deny and question/answer are reported
`UNVERIFIED` (only the empty list surfaces are checked); PR/CI/merge behaviour is exercised against real GitHub only when
`FOREMAN_E2E_GITHUB_REPO` is set (stage 8; branch protection is the `protection` stage of `github_live_extras.sh`, see the evidence doc), and otherwise not at all
(see `scripts/e2e/multi_repo.sh` for the fake-`gh` PR flow); the Claude provider paths are not exercised; the
coordinator and reviewer are real LLM turns, so a wording-dependent assertion can in principle flake, and the
coordinator-crash scenario's duplicate-action check is probabilistic (see the evidence doc,
`docs/acceptance/claude-projects-acceptance-2026-10-22.md`). Layout: `scripts/e2e/claude_projects/` (`lib.sh`, `boot.exs`,
`webhook_listener.py`, `workflows/`).


### Authentication

- Set `FOREMAN_API_OPERATOR_TOKEN` on the server (the server's
  `:foreman_server, :api_bearer_token` config) and `FOREMAN_API_TOKEN` in the
  CLI's shell, to require `Authorization: Bearer <token>` on every `/api/*`
  request.
- `/api/*` also accepts `?token=<token>` for narrow tooling only (the token
  ends up in URLs and logs).
- When the server has no token configured, `/api/*` **fails closed**: every
  request gets `401` with `{"error":"unauthorized","detail":"no API token is
  configured on the server ..."}`. Set `FOREMAN_API_OPERATOR_TOKEN` before exposing the
  server. **Dev now requires it too**: `config/dev.exs` sets
  `allow_insecure_local: false` for both `/api` and `/mcp`, so set
  `FOREMAN_API_OPERATOR_TOKEN` in the shell that runs the server and `FOREMAN_API_TOKEN` in the shell of the
  CLI and any agent (the CLI sends it as `Authorization: Bearer`), and give MCP
  clients an `Authorization: Bearer <token>` header. For token-less local use
  on a trusted machine, opt in explicitly with
  `FOREMAN_API_ALLOW_INSECURE_LOCAL=true` (only the exact value `true`; the
  `test` environment sets `config :foreman_server, :api, allow_insecure_local: true`).
  A configured token is always enforced; the opt-in never weakens it, on `/api`
  or `/mcp` (`ForemanServer.MCP.Auth` used to let a token-less `/mcp` request
  through whenever the MCP opt-in was on, even with a token configured; that is
  fixed). `foreman init --force` calls
  `POST /api/admin/workflows/install`, so it needs the token (or the opt-in)
  too. See "Auth postures" in `docs/lessons/operator-reference.md`.

#### Operator and seat credentials

`FOREMAN_API_OPERATOR_TOKEN` is the **operator** credential: full `/api` access,
including the merge gate (`merge_approve`, `run.pr.merge`,
`run.pr.waive_evidence`). To give an agent a credential that cannot merge, also
set `FOREMAN_API_SEAT_TOKEN` on the server (`:foreman_server, :api_seat_token`;
optional, unset or empty means no seat credential; it must differ from
`FOREMAN_API_OPERATOR_TOKEN`, an equal pair refuses to boot, and so does a seat token with no
`FOREMAN_API_OPERATOR_TOKEN` while `FOREMAN_API_ALLOW_INSECURE_LOCAL` is on, since every
unauthenticated caller would then be the operator). Mint the seat token with
`foreman seat-token generate` (`--force` to rotate): it writes `~/.foreman/seat-token`
(or `FOREMAN_SEAT_TOKEN_FILE`) with mode 600 and does not print the value. Start the server with
that file's content as `FOREMAN_API_SEAT_TOKEN`; the server reads it at boot, so restart it after
a rotation or the old token stays the accepted one. The agent then sets
`FOREMAN_API_TOKEN=<the seat token>` for the CLI. The seat token is accepted only in
the `Authorization: Bearer` header (in `?token=` it is a plain `401`, like any wrong
token). A **seat** may:

- `GET`/`HEAD` any `/api` route;
- `POST /api/commands` with a `type` of exactly `task.create`, `run.cancel`,
  `run.pr.fix_ci`, `run.pr.address_comments` or `run.pr.resolve_conflicts`.

Everything else answers `403 {"error":"role_forbidden","role":"seat","type":<type or null>}`
and nothing is dispatched: merge, evidence waiver, PR creation, run/project
lifecycle and steering, approvals, `threads/*` writes, memory, library,
environment and secret writes, `/admin/*`. (Command types are refused by the command
gateway itself, so the same rule covers every caller; other writes are refused
before the controller. A `task.create` that asks for `auto_approve` is refused too:
the approval it would issue is operator-only.) A seat therefore submits with
`foreman run submit --auto-approve=false ...` (the task is created, not started),
and an operator, with the operator token, starts it with
`foreman task approve <task-id>` (see [`foreman task approve`](#foreman-task-approve)).
The seat token is not
accepted on `/mcp` or the browser dashboard, which take the operator token
only.

## Projects workflow

This chapter is the guided path through a project's whole life, from setup to
merge. Each step names the detailed section that holds the exact rules, limits
and endpoints. Two invariants run through every step:

- **The merge gate is operator-only.** Only `foreman run approve-merge` and
  `foreman run merge` (commands `merge_approve`, `run.pr.merge`) merge a PR, and only
  `foreman run waive-evidence` (`run.pr.waive_evidence`) waives PR evidence. The
  coordinator, the PR watcher, auto-fix, notifications and every MCP tool can
  observe, propose and fix, but cannot approve, waive or merge.
- **Everything is a command or a projection read.** The CLI, the LiveView
  workspace and MCP all use the same `POST /api/commands` allowlist and
  `GET /api/*` reads ([Operator API surface](#2-operator-api-surface)).

### Set up a project

Start the server (`devbox run server`), then register the project and link its
task provider (see [Create a project](#create-a-project) and
[Task-provider (Beads) enablement](#10-task-provider-beads-enablement)). Ask the
server what is missing or misconfigured:

```bash
foreman project recommend project-123
foreman doctor --project project-123
```

Recommendations are read-only checks with a severity and a fix
([Setup recommendations](#setup-recommendations)). To bring existing work into a
project, use `foreman project adopt --kind run|jobsite|task --id <id> --into project-123`
(move, continue, or `--new-project` to mint; see
[Moving a session into a project](#moving-a-session-into-a-project)).

### Instructions, memory and library

Three kinds of standing context reach every agent launch on both doors through
one producer, `ForemanServer.ProjectContext.build/2`
([Standing context](#13-standing-context)):

| What | Who writes it | Command | Detail |
|------|---------------|---------|--------|
| Goal and instructions (16000-character limit) | Operator | `foreman project update --goal "..." --instructions-file ./INSTRUCTIONS.md project-123` | [Project settings](#project-settings) |
| Memory (durable topics, `.foreman/memory/`) | Agents and operator | `foreman project memory write --name conventions --file notes.md project-123` | [Project memory](#12-project-memory) |
| Library (read-only files, `.foreman/library/`) | Operator | `foreman project library add --name specs project-123 ./docs/specs` | [Project library](#121-project-library) |

Memory is agent-written and is rendered as informational notes, never as
instructions. Environment variables, secrets, the setup script and the network
policy are separate records ([Environment, secrets, setup script and network policy](#environment-secrets-setup-script-and-network-policy)):
`foreman project env set|unset|list`, `foreman project secret set --from-env`,
`foreman project setup-script`, `foreman project network`. Check what an agent
would actually receive with `foreman project context project-123`.

### Work in threads, and steer them

A **thread** is one unit of agent work: a workflow run (with its task) or a
jobsite. Threads are a read model over existing projections
([Operator API surface](#2-operator-api-surface), `/api/projects/:id/threads`):

```bash
foreman thread list --project project-123
foreman thread steer --message "use the v2 API instead" run:<run-id>
foreman thread stop run:<run-id>
foreman thread resolve run:<run-id>
```

Steering a running claude or pi phase writes your message into the live agent session
(no pause); anything else is pause, commit partial work, resume with your message
injected once into the next phase prompt ([Steering](#steering-v1-and-thread-housekeeping)).
`resolve` is a disposition flag; it never stops a run. Terminal threads without a
PR resolve themselves after `idle_resolve_after_days` (default 7), and a thread
resolves when its PR merges.

### Overview and the workspace

The Overview answers "what needs me?": threads grouped as Ready for review,
Waiting on you, Working, Landing, Idle and Resolved, plus an `attention` signal
([Project Overview](#project-overview); `foreman_overview` over MCP). The
browser view is the LiveView workspace at `/dashboard/projects/:id` (one thread's
conversation at `/dashboard/projects/:id/threads/:thread_id`, settings at
`/dashboard/projects/:id/settings`), behind the same bearer-token guard as
`/dashboard/runs` ([Project workspace](#141-project-workspace-liveview)). Open it
with `foreman project open <project-id>` ([Open the project
workspace](#open-the-project-workspace-in-a-browser)) or by hand with `?token=`.
It subscribes to the projection; it does not poll.

### Talk to the coordinator

Every project has one durable coordinator conversation. Paste a bug or a task
list; the coordinator answers, asks, proposes or starts threads, and routes
follow-ups ([Project coordinator](#14-project-coordinator);
[Chat with the project coordinator](#chat-with-the-project-coordinator)):

```bash
foreman project chat project-123 "triage the failing nightly build"
```

It acts through a closed command set and can never merge, approve, archive or
retry. Tuning (`coordinator_propose_before_start`,
`coordinator_max_active_threads`, `coordinator_reuse_threads`) is enforced by the
server, not by the prompt. It can register a repository (`add_repo`) or create a schedule
(`schedule`) only when you ask for it in your own words, with the checks of
`foreman project repo add` and `foreman project schedule create`. Thread counts in its replies are not the model's
arithmetic: the context carries the Overview's counts per group (a `STATUS`
section) and a reply that talks about thread status gets a
`Status (computed by Foreman from the Overview): ready for review 2 · ...` line
appended.

### Approvals and questions

When an agent is denied a tool or asks a question, the thread shows as
`waiting_on_you` ([Needs you](#needs-you-approvals-and-questions)):

```bash
foreman approvals list --project project-123
foreman approvals approve --run <run-id> --call <tool_call_id>
foreman questions list --project project-123
foreman questions answer --run <run-id> --question <id> --text "yes, use postgres"
```

The project workspace does the same without the CLI: a thread waiting on a tool call shows
`Approve` / `Deny` in its pane (open the thread in the left sidebar), and a **Questions for you** pane in the right column lists every
open question of the project with an answer box (the operator commands `tool.approve|deny` and
`question.answer`, the ones the CLI sends).

Unanswered tool requests expire (default 30 minutes), unanswered questions after their own
timeout (5 minutes by default). Approving one tool relaxes the
approval mode for the next phase as a whole ([Approval scope](#needs-you-approvals-and-questions)).
There is no MCP tool to approve, deny or answer.

### Review, then merge

Every finished run and jobsite leaves a session archive and an automated review
([Session archive and automated review](#session-archive-and-automated-review)).
When a PR is ready the merge gate holds it for you. You approve the exact commit you
reviewed (`--head-sha`: the PR head as `foreman run prs <run-id>` or GitHub shows it),
then merge:

```bash
foreman run approve-merge --id <run-id> --approver <name> --identity github:<login> --head-sha <sha> --acknowledge-gate-off  # gate-off project (no required_checks); on a gated project drop the flag
foreman run merge --id <run-id>
```

A push to the PR after you approved voids the approval and holds the gate again: review the
new commit and approve it (the `run approve-merge` notes under "Runs" have the details).

### PR watching and auto-fix

Foreman watches each run's PR (checks, reviews, comments, conflicts) and can open
bounded fix threads: `foreman run prs|fix-ci|address-comments|resolve-conflicts|create-pr|watch-start|watch-stop <run-id>`.
Auto-fix is opt-in per project (`--pr-auto-fix`), with at most one fix in flight
per PR and a hard cap of 5 attempts per kind
([PR watching and auto-fix](#pr-watching-and-auto-fix)).

To see where a run is in its workflow, `foreman run phases <run-id>` lists each phase with its
status. The Herdr sidebar in `ops/herdr-sidebar/` shows this, the live transcript and the run's
changes in a tab per run.
The report each completed phase wrote is readable over HTTP (`GET /api/runs/<id>/artifacts` lists
them, `GET /api/runs/<id>/artifacts/<phase-id>` returns one, capped at 256 KiB; see the
[CLI reference](cli-reference.md)); there is no CLI verb for it. Reports usually live in the run's
worktree, which is cleaned up after the run, so Foreman keeps a copy of each report at
`~/.foreman/runs/<run-id>/archive/phase-<index>.md` when the phase completes (only while the file
still matches the digest recorded for it) and serves that copy once the original is gone or no longer
matches that digest: the
single-report body says which file it read in `source` (`recorded` or `archive`). On each server
start a background pass archives the reports of earlier runs whose files still exist and still
match, and the server log ends it with one summary line:
`Run artifact backfill: archived N, already archived M, missing K, mismatched J, failed F`. A run
whose worktree was already cleaned before the archive existed stays `missing`. Nothing deletes the
archive: remove `~/.foreman/runs/<run-id>/` to reclaim the space.

### Notifications

`ForemanServer.Notifier` maps run, review, approval and PR events to outbound
Telegram, Slack or webhook messages through `ForemanServer.Messaging`: failures,
stalls, a run the crash-loop detector blocked or the stuck detector flagged,
questions, approvals and CI failures always (unless a project says `off`), and,
with `every_turn`, also completed runs and jobsites, review verdicts and a PR
that is ready for review. A project chooses how much it hears with
`foreman project update --notification-preference every_turn|blocked_only|off
project-123` ([Outbound messaging delivery](#outbound-messaging-delivery)).
`foreman doctor` has a `notifier` row that says whether notifications are off,
on and able to deliver, or on but not able to (invalid config, notifier or
dispatcher stopped, events refused).

### Schedules

A project can own cron or interval schedules that create (and by default
approve) a task each time a slot falls due:

```bash
foreman project schedule create --project-id project-123 --name "Daily triage" \
  --cron "0 9 * * 1-5" --prompt "Triage new issues and summarise" --workflow fix
foreman project schedule list --project-id project-123
foreman project schedule update --project-id project-123 --id <schedule-id> --every 6h
```

Rules (UTC only, no catch-up storm, overlap policy, exactly-once fire) are in
[Scheduled tasks](#122-scheduled-tasks).

### Usage, limits, pause and resume

```bash
foreman usage --project project-123 --by day
foreman project settings project-123
foreman project update --max-concurrent-runs 2 --daily-thread-cap 20 project-123
foreman project pause project-123 --reason "release freeze"
foreman project resume project-123
```

Usage groups tokens and provider-reported cost by day, model, provider, role or
thread; cost is "unknown", never estimated by Foreman ([Usage and cost](#usage-and-cost)).
Limits are enforced server-side at admission, and a paused project refuses new
work while in-flight runs keep going ([Pause, resume and reactivate](#pause-resume-and-reactivate)).

### Not verified against the live service

These paths were built and tested with fakes only and are **UNVERIFIED** live:

- Resuming a **Claude** provider session in the cases not run live: models other than `haiku`, the fix thread of a run whose phase used `approval_mode: prompt` or
  recorded no session, the Address comments and Resolve conflicts fix kinds with claude, and a PR fix thread in the docker sandbox (`docs/acceptance/live-claude-prfix-resume.md`,
  "Not exercised"). `pi` sessions are verified and bound to their working directory.
- The phase-wide effect of approving a tool on a **Claude** run (spike S2).
- The refusal of a merge by GitHub's **`required_linear_history`** rule itself: the branch-protection run set it and the squash merges it observed left one-parent commits, but no merge-commit merge was attempted.

Verified live and therefore not in this list: merge under GitHub **branch protection** (a required review and required status checks; refusals reach the operator
verbatim, the same approval and head pin merges once every rule is met: `docs/acceptance/live-github-branch-protection.md`), GitHub's refusal of an operator merge, and the E9 PR
paths (webhook deliveries, force-pushes, check re-runs, merge-conflict resolution, unresolved review threads, the workspace PR action buttons, the `pr_auto_fix` policy):
`docs/acceptance/live-github-protection-ui-autofix.md`, `docs/acceptance/github-live-run.md`. Also verified live, with a real claude (`haiku`): a PR fix thread resuming its run's
Claude session on a real GitHub PR (`docs/acceptance/live-claude-prfix-resume.md`, `foreman-nufr9`) and a jobsite resuming after a crash in its first iteration
(`docs/acceptance/parity-audit.md`, `foreman-cm8nv`).

Multi-repo projects are not part of this chapter.

## Core Concepts

### Projects

A project is a repository registered with Foreman. Commands operate on
one project at a time via `--project-id`/`--project`.

**Project environment.** A project's `config.env` (a map of variable name to
value) is delivered to every workflow-phase agent of that project's runs. It is
the base layer. The `FOREMAN_*` namespace is reserved for Foreman
(`FOREMAN_RUN_ID`, `FOREMAN_ARTIFACT_PATH`, ...): a `config.env` key with that
prefix fails the phase before any agent launches
(`reserved_project_env_keys`) instead of being silently overridden or passed
through. Values of secret-named keys
(names containing `API_KEY`, `TOKEN`, `PASSWORD`, `SECRET`, `CREDENTIAL`, ... as
underscore-delimited words) are redacted from
worker logs, but `config.env` itself is still stored in project event payloads;
a real secret store is a separate, later feature.

**Context window for gateway models.** The claude CLI assumes a 200k window for a model name it does not recognise (e.g. a LiteLLM alias such as `Minimax-M3`) and may compact or refuse near 200k. Declare the real window in the project environment, e.g. `CLAUDE_CODE_MAX_CONTEXT_TOKENS=512000` (the LiteLLM entry's `max_input_tokens`). Foreman never infers it from the model name. The agent images pin the CLI via the `CLAUDE_CODE_VERSION` build arg (>= 2.1.308). Measured 2026-10-31 against a stand-in gateway with no provider (`docs/acceptance/context-window-probe.md`): CLI 2.1.308 auto-compacts at about 176k claimed tokens for such a name and at about 488k with the variable set to 512000. Verified live 2026-11-01 (`docs/acceptance/context-window-live-run.md`, foreman-gppjx): a real claude 2.1.309 run through a LiteLLM proxy for `Minimax-M3`, with the variable in the project environment and the key as a project secret, made 16 requests up to 252,542 tokens, 5 of them above 200k, with no compaction, and the CLI's own record named a 512000 window (200000 without the variable). Not verified: a docker jobsite, and a per-model window declared once in configuration (not built: the project environment is the only channel).

**Base branch.** A run's base branch is the registered checkout's current branch at the
moment the run's first phase starts, latched for the run; the base COMMIT is
that branch's fetched `origin/<branch>` tip, or its local tip when `origin`
gives none (see the `base` description in "Task and run lifecycle, at a
glance"). There is no per-project `default_branch` setting: `project
update`/`register` payloads that carry one are rejected with
`setting_removed: default_branch`.

### Create a project

```
foreman project create \
  --id project-123 \
  --path /srv/foreman/project-123 \
  --task-provider beads \
  --task-provider-database-path /srv/foreman/project-123/.beads
```

The database path is required for Beads only. A Kata-backed project needs none: `--path` (absolute) becomes the kata working directory (see "Task-provider (Beads) enablement", subsection "Kata task provider").

```
foreman project create --id project-123 --path /srv/foreman/project-123 --task-provider kata
```

### Get one project

```
foreman project get project-123
```

### Update a project

```
foreman project update --task-provider beads --task-provider-database-path /srv/foreman/project-123/.beads project-123
```

Switching to Kata takes no database path; the CLI sends the project's registered (absolute) path as `config.cwd`:

```
foreman project update --task-provider kata project-123
```

### Delete a project

```
foreman project delete project-123
```

### List projects

```
foreman project list
```

Use `foreman project list --include-archived --format json` when you need archived projects or raw JSON.

### Open the project workspace in a browser

```
foreman project open project-123
```

Opens `/dashboard/projects/project-123` in the default browser, with the token in
the URL. It requires `FOREMAN_API_TOKEN` (the browser workspace has no
unauthenticated mode) and first checks that the project exists, so an unknown id,
a wrong token or an unreachable server is an error and no browser is launched.
On success it prints one line (`opened ... in your browser (token from
FOREMAN_API_TOKEN, not printed)`); the token is never printed.

- **Limit:** the check proves the project exists and the API accepts the token. It
  does not prove the dashboard accepts it: a server with no token configured serves
  `/api` but answers `401` on `/dashboard`.
- **Security:** the token travels in the URL, so it is briefly in the opener's
  arguments and then in the browser's history and address bar. That is the same
  exposure as typing `?token=` by hand. There is no flag that prints the token.
- There is still no CLI command that prints the Overview; this verb opens the
  workspace that shows it.

`project delete` **archives** a project; it never purges anything. It is
**rejected** while the project has active runs; pass `--force` to print the
blocking run IDs. Archived projects are hidden from the default list, refuse new
work, stay readable by id and with `--include-archived`, and come back with
`foreman project reactivate <id>`. In-flight runs (a PR fix included) are not stopped by the archive: they keep running and complete inside the archived project;
new work is refused until `reactivate`. The event history, runs, tasks and any
`.foreman/` artifacts are kept (see `docs/decisions/project-delete.md`); there is
no operator command that hard-deletes a project.

### Moving a session into a project

`foreman project adopt` brings an existing run, jobsite or task into a project.
*Move* re-homes it (a run moves with its task and that task's other runs) and
updates its archive manifest; the original events keep their project, and
`ReviewRecorded` keeps pointing at the original project. A session that is still
running (or paused) cannot be moved; use *Continue* instead, which starts a new
task in the target project seeded from the session's archive and leaves the
original running (add `--fork` and the new thread forks the session's provider
session instead, so the agent remembers the conversation; it is refused, never
degraded, when there is no session to fork; add `--from-source-branch` to either
and the new thread's worktree is cut from the session's own branch instead of the
project's current branch, so the earlier changes are in it; it is refused, never
degraded, when the session recorded no branch or the project's repository lacks
it). *Mint* (`--new-project`) creates a project from the session's
repo and goal and moves the session into it. Tasks imported from beads stay in
their source project, and a session's repo must be the target project's path or one of
its attached repositories (`foreman project repo add`; `--add-repo` attaches the
session's repository to the target first when it is not one of them).
See `docs/cli-reference.md` (`foreman project adopt`).

### Setup recommendations

`foreman project recommend <id>` (also `GET /api/projects/<id>/recommendations`
and the read-only MCP tool `foreman_project_recommendations`) lists what is
missing or misconfigured: the beads task provider not wired, no AGENTS.md or
CLAUDE.md, no CI, `gh` not logged in, workflows not installed, empty goal or
instructions, a configured provider that is not installed, a paused project.
Each item has a stable id, a severity (`action`, `warn`, `info`) and a fix: a
Foreman command computed from what was observed, or manual advice. Checks are
read-only and bounded (5 s per external command); a check that cannot run
produces no recommendation rather than a false alarm. `foreman doctor` reports
server, provider and workflow readiness (`--project` adds this summary).

Two further checks: `branch.default_unresolved` (the project's repository is on a
detached HEAD, so Foreman cannot resolve the branch its pull requests target) and
`settings.env_empty` (no plain variable and no stored secret name; names only,
never values). `settings.env_plain_secrets` points at
`foreman project secret set --from-env VAR <id> NAME`.

A newly registered project's coordinator conversation opens with a **setup
proposal**: the same recommendations (most severe first, at most ten, each with
its fix) posted as one `setup_proposal` message; it needs no provider call. Send
`/setup` in the conversation for a fresh one (it starts no model turn). Reply
`apply N` to have the coordinator run the fix for item N. Only a Foreman-computed
command fix is applicable (today: wiring the beads task provider through
`project.update`, and `project.resume` for a paused project), never manual advice,
and a turn with machine authority (a report or an MCP message) cannot apply one.
See "Project coordinator" (chapter 14).

### Chat with the project coordinator

```
foreman project chat project-123 "fix the login bug"
```

Posts the message, then prints the coordinator's reply and action notes as they arrive. Use `--no-wait` to return immediately, `--history 20` or `--since <seq>` to read the conversation, `--format ndjson` for scripting and `--restart` to restart a wedged coordinator (exit code 3 means it is unhealthy). See `docs/cli-reference.md`.

### Project settings

A project carries a goal, standing instructions and per-project defaults and
limits. Set them with `project update`; read them with `project settings`:

```
foreman project update --goal "Ship the v2 importer" --instructions-file ./INSTRUCTIONS.md project-123
foreman project update --thread-model opus --thread-effort high project-123
foreman project update --max-concurrent-runs 2 --daily-thread-cap 20 project-123
foreman project update --clear instructions project-123
foreman project settings project-123
```

| Setting | Limit | Meaning |
|---------|-------|---------|
| `goal` | 2000 characters | What the project is for |
| `instructions` | 16000 characters (`String.length`, like Claude Projects) | Standing instructions for every thread |
| `thread_model`, `thread_effort` (`low`/`medium`/`high`) | | Default model/effort for the project's threads |
| `coordinator_provider` (`pi`/`claude`), `coordinator_model`, `coordinator_effort` | | Provider, model and effort of the project's coordinator agent (see [Project coordinator](#14-project-coordinator)) |
| `max_concurrent_runs` | 1..1000 | Runs the project may have active at once; unset means 3 (server default `:max_concurrent_runs_per_project`). Further runs wait in the project's own queue |
| `daily_thread_cap` | 1..10000 | Threads (workflow runs plus jobsites) the project may start per UTC day |
| `library_collect_produced` | `true`/`false` | Register each run's artifacts and session-archive files in the project library (default off; see [Project library](#121-project-library)) |
| `coordinator_propose_before_start` (bool), `coordinator_max_active_threads` (1..50), `coordinator_reuse_threads` (bool) | | Coordinator tuning enforced by the server; clearable with `--clear` |
| `notification_preference` | `--notification-preference` | `every_turn`, `blocked_only` (default when unset) or `off`: which of this project's events reach the outbound messaging provider; clearable with `--clear` |
| `pr_auto_fix` | JSON object (`--pr-auto-fix`) | Opt-in PR auto-fix policy: `kinds` (`ci`, `comments`, `conflicts`), `max_attempts` 1..5, `cooldown_seconds` 0..86400 (see [PR watching and auto-fix](#pr-watching-and-auto-fix)) |
| `repo_allowlist` | `--repo-allowlist <abs-path-prefix>` (repeatable) | Operator-only: absolute path prefixes under which a thread may attach repositories to its run (off while empty; `--clear repo_allowlist` turns it off; see [Repositories](#repositories)). Not settable over MCP |
| `max_repos_per_run` | 1..1000 (`--max-repos-per-run`, default 4) | Operator-only: most repositories one run may hold, primary included. Not settable over MCP |
| `required_checks` | `--required-checks <json>` (a JSON array of at most 20 entries `{"name", "kind": "check_run"\|"status_context", "workflow"?, "allow_skipped"?}`; `[]` = gate on with no checks; unset or `--clear required_checks` = off) | Operator-only: the checks a PR must show before the merge gate accepts it (see [PR watching and auto-fix](#pr-watching-and-auto-fix)). Not settable over MCP or by the coordinator. Setting it needs a durable idempotency store while `:require_durable_store_for_gating` is on. Since Phase 1 PR 8 a project with it set has `approve-merge` refused unless the PR's evidence for the approved head is eligible or waived (unset: no evidence refusal) |
| `pr_body_headings` | `--pr-body-heading <heading>` (repeatable; at most 10 headings, each 1..200 characters and starting with one to six `#` characters; `--clear pr_body_headings` turns it off) | The markdown headings a pull request Foreman opens must carry, in order. When set, the pull-request body is built from these headings and what the run knows; when unset, the body is the one the task or workflow produced (see **Pull-request body template** below) |

Text values are trimmed and `CRLF` is normalised to `LF`; a blank value clears the
setting. Validation is done once, by the server, and its error is shown verbatim
(for example `{:instructions_too_long, 16001, 16000}`). `status` is not settable
through `project update`: use `pause` / `resume` / `reactivate`. Unknown config keys
are rejected (`{:unknown_setting, key}`).

**Pull-request body template.** A project that sets `pr_body_headings` gets a
pull-request body that always carries those headings, in the order given:

```markdown
## Summary

<the task title and description>

## Testing

- `abc1234` feat: the change
```

Foreman fills the headings from what the run knows, in the order given: the task
under the first heading, the run's commits (`git log` between the run's base
branch and its own branch) under the next, and the phase artifact — named
relative to the repository, never by its host path, with the review findings
section — under the next. A source Foreman has nothing for (a run without a task
or without an artifact) is skipped and the next one moves up to that heading.
Any content beyond the last heading goes under that last heading. A heading
Foreman has nothing for reads
`_Not recorded by Foreman._`: it never leaves a heading empty and never invents
content. A heading list the server refuses is reported with the
reason (`{:pr_body_headings_entry_invalid, heading}`,
`{:pr_body_headings_too_many, count, limit}`,
`{:pr_body_headings_invalid, value}`).

The template applies to the pull request Foreman opens for the run. A phase
pull request — one a workflow phase opens for its own work — keeps that
phase's own body, which is the phase report rather than the run's task,
commits and artifact. The run's own pull request uses the headings the project
had when the run started; one opened through `run.pr.create`, or for another
repository of the run, reads the project's current headings. When `git log`
fails, the commits heading says so with the exit code only: git's own output
stays in the server log, never in the public body.

Set it from the CLI, one flag per heading:

```bash
foreman project update <id> \
  --pr-body-heading '## Summary' \
  --pr-body-heading '## Testing' \
  --pr-body-heading '## Risk' \
  --pr-body-heading '## How to revert' \
  --pr-body-heading '## Directed by'
```

**Model and effort precedence.** An explicit phase `models.default` wins over the project's `thread_model` /
`thread_effort`, which win over the provider default. The project value is read
once when a run's executor starts (a resumed run reads the project's current
value). `thread_effort` is delivered as `reasoning_effort` only to providers whose
adapter declares it (logged and ignored otherwise, never an error).

**Limits.** `max_concurrent_runs` (default 3 when the project sets none) is enforced
by the project's own run-slot queue, which holds the runs above it in FIFO order. There
is no global cap: one project's queue never delays another's, total concurrency is the
sum of per-project limits (there is no machine-wide ceiling), and the old server-wide
`config :foreman_server, :max_concurrent_runs` is retired (a leftover value is ignored
and logs one warning at boot). The daily thread cap counts a workflow run (a PR-fix follow-up run included) at
reservation; the (N+1)th thread of the UTC day is refused
(`{:daily_thread_cap_exceeded, N, day}`). Refused admissions are not terminal: the task stays approved and is
retried when the project resumes or its settings change. `project settings` (and
`GET /api/projects/<id>/settings`) shows the effective limits, usage today,
`resets_at`, the count of deferred tasks, and the slot usage `running_runs` (runs
holding one of the project's slots) and `waiting_runs` (runs queued behind them).

### Repositories

A project's `path` is its primary repository (id `main`). Extra checkouts that
already exist on the server host can be attached with
`foreman project repo add --id <repo-id> --path <abs-path> <project-id>` and
detached with `repo remove`; `repo list` (or `GET /api/projects/<id>/repositories`,
also `repositories` in the project JSON) shows them, primary first. Adding is
operator-only (there is no MCP write tool; `foreman_project_repo_list` is
read-only). The server canonicalises the path (symlinks resolved), requires a git
work-tree root, and refuses a duplicate path or a second checkout of the same
`origin`. Changing the primary with `project update --path` is validated the same
way. Policy settings `repo_allowlist` (absolute path prefixes; `..`, relative
entries and `/` are rejected) and `max_repos_per_run` (default 4, range 1..1000) are
operator-only containment settings, stored via `project.update`: set them with
`foreman project update --repo-allowlist <abs-path-prefix> <project-id>` (repeatable;
the flags given replace the whole list; `--clear repo_allowlist` turns the feature
off) and `--max-repos-per-run <n>`; `foreman project settings <project-id>` prints
both. They are deliberately **not** settable through the MCP
`foreman_project_settings_update`, so an agent cannot widen its own reach. A run may span several repositories (the multi-repo run gate is
open by default). Each repository the run changed gets its own branch and
PR (untouched repositories get none); sibling PRs are cross-linked in their
bodies. A repository whose push or `gh` fails does not stop the others: the run
completes (read as `completed_with_errors` on the dashboard) and
`foreman run retry-pr --id <run> --repo-id <repo>` opens the missing PR once the
cause is fixed. Each PR has its own merge gate (`approve-merge`/`merge` take
`--repo-id`; each approval names that repository's own PR head). A run with `stack_pr: true` phases cannot span several repositories
and is refused at start. An operator can close the gate again with
`config :foreman_server, :multi_repo, runs: false` (new multi-repo runs are then
refused at start with `multi_repo_runs_disabled`; single-repo runs are unaffected).

**Rollback caveat (release note).** Single-repository runs write no new event keys, so
rolling back to a build without multi-repo support is safe as long as no multi-repo run
has happened. The first multi-repo run writes events carrying `repo_id`/`repo_ids`,
which an older binary cannot replay: after that run rolling back is NOT safe.
`runs: false` stops new multi-repo runs but cannot remove events already written.

**Live proof.** `devbox run -- sh scripts/e2e/multi_repo.sh` (POSIX sh; `E2E_PROVIDER`
defaults to `pi` with `minimax/MiniMax-M2.7-highspeed`; `E2E_STAGES`, `E2E_KEEP=1`,
`E2E_TRANSCRIPT=<file>` and the other knobs are listed in the script header) runs
one real task over two scratch git repositories with local bare origins, a recording
fake `gh`, a private port and a private database, and asserts the whole flow:
two worktrees, an edit made through the sibling path, commits and pushed branches in
both repositories, two PRs, the archive (`diffs/b.patch`, manifest `repositories[]`),
the per-repository merge gate, a read-only-origin failure recovered by `run retry-pr`,
and an unchanged single-repository run on the same server. It exits non-zero naming
the failing assertion. It never creates GitHub repositories (`E2E_GITHUB=1` is refused).
The recorded run is `docs/lessons/multi-repo-e2e-2026-10-21.md`.

#### Targeting repositories, letting a thread add one, fan-out

The `task.create` command (HTTP `/api/commands`) and the MCP `foreman_task_create` accept `repo_id` (the
repository the run is rooted in; default the project primary) and `repo_ids`
(additional repositories). Unknown ids, duplicates, an extra equal to the primary
and a total above `max_repos_per_run` (primary included) are refused at creation.
Runs rooted in or spanning other repositories are admitted while the multi-repo gate
is open (the default).

A thread can ask for another repository with the write tool
`foreman_run_request_repo` (`run_id`, and `repo_id` or an absolute `repo_path`).
It is **off** until an operator sets `repo_allowlist` (`foreman project update --repo-allowlist`): every
request, for registered and unregistered repositories alike, must resolve (symlinks
followed) inside an allowlisted prefix, and the run may hold at most
`max_repos_per_run` repositories. An unregistered git checkout inside the
allowlist is registered first. The repository's worktree is created at once but
is effective in the **next phase**. Every request, allowed or denied, is recorded
(`RunRepoRequested` on `run_repo_audit:<run_id>`). A thread cannot merge or approve.

`foreman_task_fanout` (write tool; `project_id`, `title`, `prompt`, `workflow`,
`repo_ids` or `"all"`, optional `fanout_id`) creates one independent task per
repository (`<fanout_id>-<repo_id>`, each its own run and PR). Retry with the same
`fanout_id` to stay idempotent; rejections (paused/archived project, unknown repo)
are reported per repository and keep the tasks already created.

### Usage and cost

`foreman usage` shows what a project's threads (workflow runs and jobsites) consumed, grouped by model
(default), `day`, `provider`, `role` (`thread`, `coordinator`, `review`) or `thread`:

```
foreman usage --project project-123 --from 2026-10-01 --by day
```

```
DAY         INPUT  OUTPUT  CACHE-READ  CACHE-WRITE  TOTAL   COST
2026-10-01  1200   340     8000        900          1540    0.0210*
2026-10-02  400    90      -           -            490     -
TOTAL       1600   430     8000        900          2030    0.0210*

2 events with unknown cost ("-" = no cost reported, "*" = partial sum)
daily thread cap: threads today: 3/10, resets 00:00 UTC, 4 deferred today
```

Cost is provider-reported or unknown. `-` (JSON `cost_usd: null`) means the provider reported no cost, which is
not the same as free; `*` marks a sum over only the events that reported one, and `cost_unknown_events` counts
the rest. Foreman never computes a price. `--from` / `--to` are inclusive UTC dates spanning at most 366 days;
`--limit` caps the thread rows (default 50, max 500); `--format json` prints the server response unchanged.
The same data is `GET /api/projects/<id>/usage?from=&to=&group_by=&limit=` (422 `invalid_range`,
`range_too_large`, `invalid_group_by`, `invalid_limit`; 404 for an unknown project) and the MCP read tool
`foreman_usage_get`. The response also carries the `limits` block (including `deferred_today` /
`deferred_by_reason`, the durable count of tasks refused today by the daily cap or pause) and
`cache_hints`, one per thread: `cache_read_ratio`, `idle_seconds` and `likely_cold` (`null` when the provider has
no configured cache TTL; the TTLs are `config :foreman_server, :usage, cache_ttl_seconds:`, claude 300 by
default, an assumption to tune per provider). Usage covers the last 366 days per project. Jobsite iteration
usage and reviewer-agent usage (role `review`, attributed to the reviewed run or jobsite) are included; a
jobsite that reports through worker events is not counted twice. Coordinator turns are recorded too (role
`coordinator`: one `CoordinatorUsageRecorded` event per turn whose provider run reported usage, the repair
retry of a malformed reply summed into the same turn, a turn that then fails still counted): they are part of
the totals and of the day, model, provider and role breakdowns, but have no `thread` row and no cache hint
because a coordinator turn belongs to no thread. Their cost is `-` unless the provider reported one.

**What a claude run's cost is.** The cost of a claude run is the CLI's own estimate from the price list built into
the CLI: an estimate at list prices, not a bill. For a model name the CLI has no price for (a LiteLLM alias such as
`Minimax-M3` behind `ANTHROPIC_BASE_URL`, or a model newer than the installed CLI) it prices the tokens at its DEFAULT
model's rate and says so in its own result (`modelUsage.<model>.costBasis: "unknown"`). That is a guess, so Foreman
records no cost for the run: `-` (`cost_usd: null`), its tokens still counted, the run counted in
`cost_unknown_events` (a total that also holds priced runs shows `*`; the project settings page says `partial`). In
the gateway run measured (`Minimax-M3`, 2.35M input and 1,612 output tokens) the guess was 2.32 USD where the
gateway's own price list gave 0.26 USD for the same tokens (`docs/acceptance/context-window-live-run.md`). A price
the CLI really has counts as a price, including one the organisation set in the CLI's managed settings; at list
price the figure is right only while what you are charged follows that list, which a gateway that serves a known
model name from another model does not. For the spend of a gateway model read the gateway's own spend log: Foreman's
token counts match it exactly. Runs recorded before this change keep the figure they recorded. A run's own
`usage.cost_usd` (run status and get) sums the phases that reported a cost and does not count the others;
`foreman usage` is where a gap shows.

### Environment, secrets, setup script and network policy

Each project has one **environment record** (`config.environment`): plain
variables, an optional **setup script** and a **network policy**. It is written
only by the operator-allowlisted command `project.environment.set` (HTTP
`PUT /api/projects/<id>/environment`, or the CLI below): `project.update` and
`project.register` reject an `environment` key, because the setup script is
arbitrary code that runs on the server host.

```
foreman project env set project-123 NPM_REGISTRY=https://registry.example
foreman project env unset project-123 NPM_REGISTRY
foreman project env list project-123
printf '%s' "$TOKEN" | foreman project secret set project-123 DEPLOY_TOKEN
foreman project secret set --from-env MY_TOKEN_VAR project-123 DEPLOY_TOKEN
foreman project secret list project-123
foreman project setup-script set --file ./setup.sh project-123
foreman project network set --mode allowlist --allow pypi.org project-123
```

| Piece | Rule |
|---|---|
| Variables | names `^[A-Za-z][A-Za-z0-9_]*$`, values <= 8 KiB, <= 100 vars. `FOREMAN_*` is reserved: `project.environment.set` rejects it (`reserved_env_name`), and a project whose stored legacy `config.env`/`config.environment` already holds one fails every workflow phase and jobsite launch LOUDLY (`reserved_project_env_keys`, naming the keys) until the operator removes it. Secret-looking names (`*_TOKEN`, `*_PASSWORD`, `*_API_KEY`, ...) are rejected with `secret_in_vars`: use a secret. |
| Secrets | Names `^[A-Z][A-Z0-9_]{0,63}$`, values <= 16 KiB. The value goes straight into the server's secret store (default: 0600 files under `~/.foreman/secrets`, dir 0700, outside any repo; `config :foreman_server, :secret_store, dir:`). **Events, projections, logs, API responses and MCP results carry only the name and a version, never the value.** The CLI reads the value from stdin or `--from-env`, never from a flag. Secrets are delivered to agents as environment variables and redacted from run logs, jobsite output and session archives (transcript, `diff.patch`, `changed-files.txt`, `request.md`, analysis files): only values present in the server environment are recognised, so a value an agent reads from a committed `.env` file or fetches at runtime is not caught (see [Session archive](#session-archive-and-automated-review)). A secret wins over a variable of the same name. If the store is unavailable at launch the run proceeds without stored secrets (warning logged). The same list (`ProjectEnvironment.secrets/1`: every secret-store value, whatever its name, plus the values of secret-named env variables) redacts project memory and the coordinator's conversation text by value, and so do the question text, tool-call input summaries, thread transcripts (at read time, so older events too), PR-fix prompts and the coordinator's recorded action parameters and turn-failure messages. A global/legacy run (no project) or a project whose environment cannot be resolved is redacted by the built-in name patterns only, with a warning in the server log (never a name or value). Values shorter than 8 characters are not matched by value unless their name looks secret. **Known limit:** where one secret is a substring of another the outcome depends on replacement order. **Known limit (observed live 2026-10-30, `foreman-mw5rz`, fixed by PR #775 and re-verified live 2026-10-31):** the server's debug request log (Phoenix `Parameters:` lines and LiveView `HANDLE EVENT` lines, in stdout, `~/.foreman/logs/foreman-server.log` and the SigNoz export) recorded the arguments of an MCP `tools/call` and the text of a chat request before redaction, so a stored value that an agent sent through an MCP tool (for example a memory write) or that an operator typed into a chat message was in the server log. `config :phoenix, :filter_parameters` now hides the free-text keys (`text`, `content`, `description`, `prompt`, `message`, `instructions`, `goal`, `body`), the MCP `params` envelope and `token` (the dashboard's `?token=`). Keys match by substring, so that layer alone would miss a free-text key added later; a `:logger` primary filter (`ForemanServer.Observability.SecretValueLogFilter`, `foreman-25sqf.1.1`) therefore also redacts every stored secret value of 8 or more characters from every log event, whatever key carries it (see the paragraph on the server's operational log under Observability). Re-verified live 2026-10-31 (`scripts/e2e/redaction_value_live.sh`, real pi agent and coordinator, two runs, before the value-based filter existed): the 22-character value had 0 hits in the server stdout log and the file log (11 occurrences before the fix). In the observed run the event store, a whole-database dump, project memory, the run archive and the webhook capture held no copy (`docs/acceptance/e2e-live-verify-2026-10-30.md`). **Accepted by policy (`foreman-4ohex`, owner decision 2026-10-31):** a stored secret the agent reads from its environment and uses is also in the agent's own event stream, which the jido_harness cache (`$HOME/Library/Caches/jido_harness/*`, `proc_*/` and `run_*/` directories) keeps on disk in plain text, outside the redacted event store, exactly like the agent's own session files (for example pi's `~/.pi` sessions); the byte-search in `scripts/e2e/redaction_value_live.sh` reports it as an INFO line, not a failure. Treat the host account that runs agents as trusted with every secret the project injects, and clear the cache directory if you rotate a secret. OS keychain backends were evaluated and rejected (docs/spikes/E4-SP1.md). |
| Delivery | Workflow runs get the project env plus secrets (Foreman's own `FOREMAN_*` values cannot be overridden: no project key may use that namespace); |
| Setup script | Runs once, right after a fresh run worktree is created and before any agent starts, as `sh -c` in the worktree with the project env and secrets plus `FOREMAN_WORKTREE_PATH`, `FOREMAN_RUN_ID`, `FOREMAN_PROJECT_ID`. Non-zero exit or exceeding `config :foreman_server, :project_setup, timeout_ms:` (default 300000; the process group is killed) fails the phase / jobsite (`setup_script_failed`, `setup_script_timeout`; jobsites: `hook_failed`). Output is bounded (64 KiB tail), redacted and written to `<artifact dir>/<run_id>/setup.log` (workflow door). It is not re-run for later phases that reuse the worktree. Remote jobsite specs still cannot supply `hooks.host.*`; the script only comes from this record. |
| Network policy | `default` (unchanged), `none` (`docker run --network none`; the agent cannot reach its provider API, so this fits offline tasks) or `allowlist` (an internal docker network plus an egress proxy sidecar permitting your `--allow` hosts and the always-allowed provider/VCS hosts; spike docs/spikes/E4-SP2.md). **Enforced on docker jobsites only**: the host sandbox with a non-default policy fails with `network_policy_unsupported`, a spec `sandbox.config.network` wider than the policy fails with `network_policy_violation`, and a workflow run (agents on the server host) cannot enforce it, so a workflow run of a project with a non-default policy is **refused** before it claims its task or creates a worktree, never run unenforced (see [Network and skill preflight](#network-and-skill-preflight)). Under `allowlist` the sandbox container's own environment carries the proxy variables (`HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` and their lowercase twins), so sandbox hooks (`hooks.sandbox.*`) and every `docker exec` reach an allowed host through the sidecar too, not only the agent. The policy's network, sidecar and sandbox container are removed when the jobsite ends; whatever a crashed server left is swept at the next boot. Everything a policy creates or governs (`none` included) is labelled `foreman.owner=<digest of this server's event store host, port and database>` and `foreman.jobsite=<id>`, and cleanup and the sweep touch only labelled objects of that owner: a similarly named container or network, or another Foreman server on the same docker host, is left alone. Objects an older Foreman created before it labelled them are not swept: remove a leftover `foreman-jobsite-*` network and its containers by hand once. |

`GET /api/projects/<id>/environment` returns the record (variable values only for
the record form; a project still on legacy flat `config.env` shows `[redacted]`
values and `legacy_env: true`), `network_enforced_on` and secret names/versions.
`PUT /api/projects/<id>/secrets/<NAME>` takes `{"value": "..."}`;
`DELETE` removes it. `project env set` on a legacy project requires `--replace`
with every variable (the old values are hidden), after which the record is used
and legacy `config.env` is ignored. The MCP tool `foreman_project_environment_get`
is read-only and returns variable and secret *names* only; there is deliberately no
MCP write tool for the environment or secrets. The settings page (section 14.1) sets and
removes variables and sets, rotates and removes secrets through the same command and the
same `ProjectSecrets` path as the CLI and HTTP; for a legacy project it merges the hidden
values on the server, so it needs no `--replace`.

### Pause, resume and reactivate

```
foreman project pause project-123 --reason "release freeze"
foreman project resume project-123
foreman project reactivate project-123
```

`pause` is reversible and **enforced**: while paused, `task.create`, run
reservation (a PR-fix follow-up run included) and BeadsWatcher imports
are refused with `{:project_paused, project_id}`. In-flight runs and jobsites keep
running (cancel them with `run.cancel`). Held beads are not skipped: the watcher
holds their line and imports it after `resume`, and tasks refused at admission are
re-admitted on resume. `reactivate` is for archived projects (and clears any
earlier pause); `resume` is for paused ones.

A run id returned by `foreman run submit` exists before admission has produced a
run. A task refused at admission (daily thread cap, paused or archived project)
keeps its run id and `foreman run get <id>` / `GET /api/runs/<id>` answers `200`
with `run.status` `deferred` and `run.reason` (or `queued` while admission is
pending), never a 404. It is re-admitted when the project is resumed, when a
`project update` changes its settings, when a finished run
frees its reservation, and when the UTC day rolls over (a task the daily thread
cap refused is retried as soon as the cap resets, with no operator action; a
timer in the Dispatcher fires at the next UTC midnight). A run slot is
only taken once the project's own limits admit the run, so a deferred run never
starves other projects.
The run ceiling is not an admission refusal: a run over the project's `max_concurrent_runs`
is admitted and waits in that project's own slot queue (see `waiting_runs`), not `deferred`;
a raised limit starts queued runs in order.

### Tasks

A task is the unit of dispatchable work. It carries a title, optional
description, a `task_type` (legacy classification field) and/or
`workflow_type` (the workflow manifest selector), and — for ad-hoc
work — a free-text `prompt`.

`foreman task create`/`get`/`retry` are REMOVED (TRD-018,
2026-09-13) — invoking any of them now produces the CLI's standard
"unknown subcommand" error. (`foreman task approve <task-id>` exists again, on
its own: it approves a task a seat created with
`foreman run submit --auto-approve=false`; see its section.) Task creation is driven by Beads instead of
an operator-invoked CLI verb:

```bash
br create --title "Fix flaky retry" --type fix
```

BeadsWatcher observes the bead (or its later transition to `status:
open`) and dispatches the internal `task.create` + `task.approve`
commands automatically — no separate approval step is needed. Use
`foreman run get <run-id>` / `foreman run list` (see "Runs" below) to
monitor the resulting run. Re-opening the bead (`br update <id> --status=open`) after
its run failed starts a new run: the watcher retries the task and re-approves it (steps
and guards under "Recovering from a preflight failure" in §7.2).

Select the workflow via the bead's type (mapped through a manifest's
`task_types:` declaration — `foreman doctor` lists the current mapping in its
`workflows.bead_types` row, and §10 explains the held types), not a CLI flag. Workflows
requiring `ImplementationContext` (`implement-trd`, `implement-trd-beads`)
read the TRD path from the bead's own `agent_context.trd_path` field, set on
the bead directly (`br update <id> --agent-context '{"trd_path":"docs/TRD/..."}'`)
— there is no `--trd-path` CLI flag any more, and no separate approval step:
BeadsWatcher creates and auto-approves the task in one action when the bead
transitions to `open`.

#### Executing a Beads epic tree (`implement-trd-beads`)

An `implement_trd_beads` bead is the **root epic** of a Beads tree that Foreman
drives to completion with the ensemble `beads-build` skill. The bundled
`implement-trd-beads` workflow (name and `task_types: [implement_trd_beads]`
unchanged) dispatches `/skill:ensemble-beads-build {{implementation.bead_id}}
--foreman` — the id of the bead that triggered the task — in a single phase in
a single worktree. It declares no `timeout_minutes`, so a tree that runs for
hours has no wall-clock deadline. It replaces the earlier
`/skill:ensemble-full-implement-trd-beads <trd> --foreman` dispatch.

- **Tag an epic to have Foreman pick it up.** BeadsWatcher dispatches a bead
  only when its status is `open`, it carries the `foreman-exec` label, its
  `issue_type` is `implement_trd_beads`, and `agent_context.trd_path` is a
  non-empty project-relative path; a `trd_path` that is not a tracked regular file at the project's HEAD inside the project root (missing, deleted, a directory, absolute or escaping the project, or untracked) is treated like a missing `trd_path`: the bead is moved to `blocked` with the same remediation comment, instead of being retried forever (previously it was held transient and `task.approve` kept failing). Project-level faults (project not registered, root not a git repo) are not blamed on the bead and still proceed to `task.create`. The check re-runs every time the watcher sees the bead as `open`, so after fixing the path (commit the TRD, or `br update` the `trd_path`) reopen it as the comment says (`--status open`, or re-label) and it dispatches on the next scan. Tagging command:
  `br update <epic-id> --type implement_trd_beads --add-label foreman-exec
  --agent-context '{"trd_path":"docs/TRD/..."}' --status open`. The ensemble
  `implement-trd-beads --plan --foreman` scaffold is specified to apply exactly
  these three fields (`issue_type`, `agent_context.trd_path`, `foreman-exec`) to
  the root epic only, so Foreman picks the tree up with no manual step; plain
  `--plan` without `--foreman` tags nothing. That tagging lives in the ensemble
  repo, not in Foreman, so until it ships you tag the root epic by hand like
  this.
- **Completion is judged on the Beads graph, not on the agent.** `beads-build`
  has no exit code, so after the run's last phase commits Foreman reads the
  tree with `br show`. The run completes only if **every** parent-child
  descendant of the epic is `closed`. The epic's own status is never consulted
  (an epic left `open` over all-closed children completes; Foreman then closes
  the epic bead as for any task). A descendant a human closed mid-run counts as
  closed; `blocks` edges do not widen the tree.
- **Failure classes.** Otherwise the phase, run and task fail through the
  normal failure path and the epic bead goes `blocked` with the usual
  `foreman-run:<run_id>:<artifact_path>` transition comment:
  - `:incomplete_children` — `N descendant bead(s) of <epic> are not closed:
    <id> (<status>), ...` (the first 8 are named, then "and K more"); the full
    list is appended to the phase artifact under `## Incomplete children of
    <epic>`.
  - `:beads_tree_unreadable` (`BEADS_TREE_UNREADABLE: ...`) — `br show` failed or
    answered in an unknown shape; the run fails closed rather than passing.
  - `:beads_tree_unverifiable` — the frozen context has a bead id but no Beads
    database path.

  Runs without a frozen bead id are unaffected by this check.
- **Approval refuses what it cannot render.** Approving an
  `implement-trd-beads` task without a bead id fails with
  `{:implementation_context_failed, :bead_id_missing | :bead_id_malformed}`,
  and any `{{implementation.*}}` placeholder still unresolved after rendering
  fails with `{:implementation_placeholder_unresolved,
  ["{{implementation.bead_id}}"]}` instead of becoming an empty epic id.
- **Recovery.** Fix the graph or the bead (close, unblock or re-scope the
  listed descendants; repair `br` if the tree was unreadable), then retry the
  same epic (`task.retry` via `POST /api/commands`, or `run resume` for a
  paused run). The retry re-issues the same command for the same epic and
  `beads-build` resumes from the graph; Foreman re-reads the tree fresh, so the
  retry is judged on the graph as it is then.
- **After upgrading**, run `foreman init --force`: installed workflow copies in
  `~/.foreman/workflows/` are not refreshed automatically. Tasks approved
  earlier keep the command frozen in their snapshot.
- **What is verified, and what is not.** `test/integration/beads_epic_tree_e2e_test.exs`
  drives the whole Foreman side against a synthetic tree built with the real `br`
  (`test/support/beads_tree_fixture.ex`: an epic and two tasks, one blocked by the
  other): the epic's own `issues.jsonl` line -> BeadsWatcher -> `task.create` and
  auto-approve -> the real Dispatcher and RunExecutor -> the rendered
  `/skill:ensemble-beads-build <epic> --foreman` phase -> tree verification -> run
  and task outcome, with the epic bead closed (tree finished) or handed back
  `blocked` (a task left open, naming it). `br` is real throughout. The agent is the
  one fake: a stand-in worker that runs `br close` on the beads its scenario says it
  finishes. That proves Foreman acts on the **tree**, not on the agent's exit, in
  both directions, and that a `br`-exported tagged epic is dispatched. It does
  **not** prove that the real `ensemble-beads-build` skill accepts `--foreman`,
  resolves an epic id like `fx-ab1`, builds the tree or closes its beads, nor that
  an LLM follows the command. As of this writing the installed skill (v1.2.0) does
  not declare `--foreman` and documents epic ids as `beads-NNN` or numeric, and an
  8-minute attempt to run it for real against the fixture tree through the local
  LiteLLM proxy (model `smart_router`) closed no bead and produced no output, so no
  live end-to-end run of the real skill has been demonstrated. Treat the first
  production epic as the live test: watch it with `foreman run get <run-id>`.
- **`agent_context` as `br` writes it.** `br` 0.6.0 stores `agent_context` as a
  JSON-encoded string, not an object. BeadsWatcher decodes that string when it reads
  `trd_path`; a string that is not a JSON object is treated like a missing
  `trd_path` (the bead is blocked with the remediation comment).

### Runs

A run is one dispatched execution of a task's workflow, in its own
worktree.

```bash
foreman run list --project-id foreman --status failed --limit 5
foreman run get <run-id>
foreman run cancel --id <run-id> --reason stuck_in_recovery
foreman run pause --id <run-id> --reason operator_pause
foreman run resume --id <run-id>
foreman run remove --id <run-id>
foreman run reset --id <run-id>
foreman run approve-merge --id <run-id> --approver <name> --identity <github:login> --head-sha <sha> --acknowledge-gate-off  # gate-off project (no required_checks); on a gated project drop the flag
foreman run waive-evidence --id <run-id> --approver <name> --identity <github:login> --head-sha <sha> --waive <codes> --reason <text>
foreman run merge --id <run-id>
```

- `run cancel` marks the run terminal (`cancelled`) and kills the
  dispatched agent, including its OS-level process, via `RunControl`. The
  run reads as cancelled as soon as the agent has been signalled with
  `SIGINT`; the harness then escalates to `SIGTERM` and `SIGKILL` itself
  (5 s per step by default), so the agent can still be exiting for a few
  seconds after the run is terminal. Foreman waits for the agent to exit
  (up to 15 s), then `OrphanReaper` terminates the tool processes it
  left running in the run's worktree (`SIGTERM`, then `SIGKILL`; only
  processes whose cwd is inside the worktree and whose parent is pid 1
  are touched). A server shutdown does the same for live agents, and a
  restarted server reaps what an agent left in a worktree before reusing it.
  `run cancel` also settles the run's task: it becomes `failed` (`failure_reason`
  `run_cancelled`; the cancel's `reason` is kept as `run_terminal_reason`) and stays bound to the
  cancelled run, so it no longer reads as live work and `task.retry` takes it back to `open`
  (§4, §5). If the run had claimed the task's issue, the cancel hands it back as a failed run does
  (foreman-gxxd5): a Beads bead goes `blocked` (transition comment `foreman-run-cancelled:<run_id>`)
  instead of staying `in_progress`, so the next server start does not reopen it and `BeadsWatcher`
  does not run the task again; a Kata issue is reopened and unclaimed, with a comment. Re-open a
  blocked bead (`br update <id> --status=open`) to retry the task (§7.2).
  A run still waiting for a run slot (listed in `waiting` of `GET /api/queue?project_id=<id>`) has no run
  record and no agent yet: `run cancel` removes it from the waiting list and acknowledges its
  task (`task.run_terminated`, with the cancel's `reason`) instead of failing with
  `run_not_found`. The run stops reading as `queued` and is not re-admitted when a slot frees;
  its task is settled `failed` the same way. It never claimed its issue, so the issue is left as it
  is. The run holding the slot is untouched.
- `run pause` interrupts the current phase the same way, but first commits
  the phase's partial work to the run branch and leaves the run resumable
  (`paused`) rather than terminal — it releases the run's slot and Beads
  lease without reopening the underlying task.
- A run that stops, whether it failed, was cancelled, flagged stuck, removed or
  paused, ends every worker Foreman started for it, including the `pi` or
  `claude` process under it. The agent is cancelled first (as above) and its
  worker gets 10 s to wind down by itself (it records the cancelled turn's
  session and usage); a worker still alive after that is stopped through the
  Overwatch registry, which cancels its harness run and waits up to 15 s for the
  agent's process to exit. The registry, not `RunControl`, is what a failed run
  is cleaned up from: the executor drops its `RunControl` entry when it stops, so
  by the time `RunFailed` lands there can be nothing left to cancel. A worker that
  will not stop is logged at `error`, naming the run. Foreman also keeps one
  worker per run: a phase that starts while a worker of its run is still alive
  waits 2 s for it to exit, then fails with `agent_start_failed`
  (`{:overwatch_start_failed, {:worker_already_running, "<run-id>"}}`) instead of
  putting a second agent into the worktree. The automated reviewer still runs on a
  *failed* run on purpose (`ForemanServer.Review.Analyzer` treats `RunFailed` as a
  terminal event), so a reviewer's `pi` after a failure is not a leaked worker.
- `run resume` continues a `paused` run: it re-acquires a slot/lease,
  rehydrates the persisted worktree, and re-runs the interrupted phase from
  its last committed state onward. A resumed phase that produces no *new*
  output fails its discovery gate exactly as a first attempt would.
- `run remove` terminates the run, releases its slot and any per-DB
  Beads lease, and best-effort cleans the worktree and local branch.
  Use it when a run is wedged and you want a clean slate.
- `run reset` clears a **failed, stuck, blocked or paused** run's
  projection state so it can be resubmitted fresh; cancelled or completed
  runs are rejected with `{:run_not_resettable, "<status>"}`. A run
  blocked on an unresolved external effect is the case that needs it
  ([Restart recovery and external effects](#restart-recovery-and-external-effects)).
- `run approve-merge` opens the run's merge gate once its PR is ready, for the exact
  commit you name with `--head-sha` (required: there is no "approve whatever the head
  is"). The server reads the PR head back from GitHub (`gh pr view`) and refuses the
  approval unless it is that commit, naming both SHAs
  (`{:head_sha_mismatch, "<yours>", "<GitHub's>"}`); an approval without one is
  `{:missing_or_invalid, :head_sha}`; GitHub unreadable is a refusal, never an assumption.
  An abbreviated SHA is a mismatch, not a prefix match: copy the full one. The recorded
  head is not the authority here: the PR watch lags a push by up to a poll interval, and
  polling is opt-in. The approval pins that commit. The server accepts it only for an
  allowlisted approver identity (`ApproverAuthorizer`); anyone else gets
  `unauthorized_approver`, before anything is read from GitHub. The identity is a claim
  made by whoever holds the API token — the token is the trust boundary — which is why
  there is deliberately no MCP tool for it.
- With `required_checks` set (`[]` counts), `run approve-merge` also needs the PR's evidence to be eligible, or waived, for the head you named (Phase 1 PR 8). With it unset the gate is off and no evidence is read, but the approval is not silent: the server refuses it (HTTP 422 `:gate_off_not_acknowledged`) unless you pass `--acknowledge-gate-off`, and records that acknowledgement on the approval (`gate_off_acknowledged: true`). After the head check the server reads the PR again, records a fresh observation of its checks and risk, and decides on that. A refusal is HTTP 422 `{"error": "{:evidence_ineligible, \"<head>\", [\"<code>\", ...]}", "detail": {"status", "head_sha", "policy_version", "reasons": [{"code", "subject", "detail"}], "waived", "inputs", ...}}` and nothing is approved. Read the codes in "Approval evidence" under [PR watching and auto-fix](#pr-watching-and-auto-fix); fix the cause, or waive a waivable one with `run waive-evidence`. Other refusals: `{:head_sha_mismatch, ..}`, `{:policy_unavailable, _}` (the project's policy could not be read: never treated as "gate off"), `{:store_not_durable, _}` and `{:evidence_not_recorded, "<command>", reason}` (the fresh observation could not be recorded within its 5 s bound; retry). The decision is recorded on the approval (`MergeGateApproved.evidence`). Only the operator path can approve: a system caller is refused `{:operator_only, "merge_approve"}`.
- `run waive-evidence` waives named evidence reasons of one PR's merge gate (command
  `run.pr.waive_evidence`). `--waive` is a comma-separated list of reason codes, of which
  only `no_checks_configured`, `missing`, `skipped`, `findings_absent`,
  `findings_legacy_format`, `findings_other_sha` and `risk_high` (a recorded HIGH risk level for
  the head) can be waived (any other code is
  `{:reason_not_waivable, "<code>"}`); `--reason` is required, at most 500 characters.
  A new waiver REPLACES the earlier one for that PR, so its `--waive` list must name every code
  still to be waived (for example `risk_high` together with the check or findings reason). A
  `risk_high` waiver is bound to the risk record it was given for (its digest): any change of the
  risk record (base, findings, judgement text, check status) while the head stays uncovers
  `risk_high` again and you waive it again.
  Like `approve-merge` it needs an allowlisted approver identity (`unauthorized_approver`),
  the full PR head GitHub names (`{:head_sha_mismatch, "<yours>", "<GitHub's>"}`) and a gate
  that is still pending (`merge_gate_already_approved`); `--repo-id` addresses a
  non-primary repository's PR. The server stamps the policy version itself: the project
  must have `required_checks` set (`gate_off` otherwise; `{:policy_unavailable, _}` when it
  cannot be read). A waiver covers one head and one policy version: a push voids it, and a
  later waiver replaces it. There is deliberately no MCP tool, and a system caller is refused
  `{:operator_only, "run.pr.waive_evidence"}`. Since Phase 1 PR 8 the approval reads it: a
  waiver turns an otherwise-ineligible approval into a `waived` one when it covers every
  reason (see "Approval evidence" below). Read from the source, not observed.
- `run merge` squash-merges the approved PR on GitHub (`gh pr merge --squash
  --match-head-commit <approved sha>`). It refuses before approval (`pr_not_acceptable`)
  and if the PR head is no longer the approved commit
  (`head_moved_since_approval`), so nothing pushed after approval is merged
  unreviewed. The merge is pinned to exactly the commit you named when you approved
  (so a PR that got a Fix CI or conflict-resolution push before approval merges at that
  head). A PR that is already merged at the approved head is recorded without
  calling `gh` again, so a retry is safe. The server host needs an authenticated `gh`.
- **A push after approval voids the approval** (foreman-ehxy6). An approval covers one
  commit. When the PR head differs from it, the gate goes back to `pending`: the old
  approval and its pin are gone, `run merge` is refused (`pr_not_acceptable`) and
  `foreman run prs <run-id>` shows `merge_gate: pending` with the new `head_sha`. The head
  is seen either by the PR watch (a webhook, a poll or a Fix CI push records it; the gate
  is held again at once, as a `MergeGatePending` event with `reason:
  head_moved_since_approval` and both SHAs) or by `run merge` itself, which reads GitHub:
  it answers `head_moved_since_approval` and holds the gate again, so a PR watch that is
  off cannot leave a PR approved but unmergeable. To merge the new commit, review it and
  `run approve-merge ... --head-sha <new sha>` again; the old SHA is refused as a
  mismatch. The moved head is never adopted as the pin, and a head that later returns to
  the approved SHA does not revive the old approval: each approval is an explicit
  operator decision. An approval recorded before heads were pinned (no `head_sha` on its
  event) is pinned to the head the PR watch had recorded at that time and is voided the
  same way.
- **Multi-repository runs (E12)**: every repository opens its own PR with its own
  merge gate. `run approve-merge` / `run merge` take `--repo-id <repo>` (omit it for
  the primary repository); one call approves or merges exactly one PR, each merge
  pinned to that PR's own approved head. There is no approve-all, and merge stays
  operator-only (no MCP tool). If one repository's PR cannot be created the run
  still completes; that repository shows `pr_state: create_failed` (and the
  dashboard reads the run as `completed_with_errors`, a derived flag, not a run
  status), its worktree is kept, and `run retry-pr <id> --repo-id <repo>`
  (`run.pr.retry`, idempotent, allowed on a finished run) opens the missing PR and
  then reclaims the worktree. Single-repository runs are unchanged.

Phases have no default execution timeout: a workflow's `timeout_minutes:`
(alias `timeoutMinutes:`) is optional, and `0` or an absent key both mean
"run until it finishes" rather than falling back to a fixed ceiling.
Declare a positive `timeout_minutes:` on a phase to opt it back into a
deadline.

A phase can set `approval_mode:` (`default`, `prompt`, `auto_edit`,
`auto_approve`) to control the agent's permission mode. Without it, Claude
cannot write files headlessly; the phase then fails with
`{:permission_denied, [tools]}` rather than completing with no changes. A Claude
phase with `approval_mode: prompt` instead asks the operator per tool call while
it is running (in-flight approvals, below). pi has no per-tool permission prompts at all: its
adapter accepts only `default` and `auto_approve`, so a phase that asks pi for `prompt` or
`auto_edit` is refused before pi starts, and a pi run never raises an approval (see
[Needs you](#needs-you-approvals-and-questions)). Report
paths using `{task.projectReportsDir}` resolve under the run's worktree (or the
task/project directory), not the server's working directory.

### Restart recovery and external effects

**Resuming after a restart.** At boot, reconciliation restarts an executor for each in-flight run and the run resumes (an operator `run resume` takes the same path). Every resume is recorded as the run's `recovery`: the latest record only, with `outcome` (`resumed`, `effect_retried` or `effect_blocked`), `elapsed_since_boot_ms`, an optional `reason`, and for the two effect outcomes `effect_class`, `effect_key` and `effect_verdict`. It is `run.recovery` in `foreman run get <run-id>` and `recovery` in `foreman_run_status`; `null` when nothing was recorded. It is the `RunRecoveryAttempted` event (command `run.recovery_attempt`); the executor also emits the telemetry event `[:foreman_server, :workflow, :run_executor, :resumed]` with `elapsed_since_boot_ms`. When the resumed phase was still `in_progress`, a `PhaseRetried` with reason `resumed` is appended: the phase stays `in_progress` and `attempt` advances by one per restart.

If the resume had to re-provision the run's worktree, the first phase event afterwards (that `PhaseRetried`, or the next `PhaseStarted` when no phase was in flight) carries `prior_worktree_discarded` (`{name, path}`): uncommitted changes in that worktree were **not** carried over. It is recorded only when a worktree could have held work (worktrees enabled for the workflow and at least one phase had started), so a run with none does not claim a loss. It shows on `current_phase.prior_worktree_discarded` in `foreman_run_status`. A `git worktree prune` that fails during resume fails the run with `{:resume_worktree_prune_failed, repo_path, code, output}` (it used to be reported as `:resume_context_unresolvable`).

**A worktree already on disk is reused, not recreated.** When the run provisions its worktree and the path already holds one registered on the expected branch (a relaunch, or a resume that found no worktree entry), the run reuses it instead of failing with `{:git_worktree_create_failed, 128, ...}`. It is taken as it stands: nothing in it is reset, checked out or cleaned, so uncommitted work survives; agents a dead server left running in it are reaped first (one that survives fails the phase); the project's setup script does not run again (it runs once, on a worktree the run created); and a failure while provisioning a secondary repository never removes it or deletes its branch. A resume that found no worktree entry records `prior_worktree_discarded` (`path` `null`) before provisioning looks at the disk, so when provisioning then reuses a worktree that was on disk the record is wrong: that worktree and its uncommitted changes were kept. A path that cannot be reused fails with `{:worktree_path_unusable, path, reason}`: `{:branch_mismatch, branch}` for a worktree on another branch, `:not_a_git_worktree` for a directory that is not a git worktree of the project's repository, `:worktree_checkout_broken` for a stale registration whose checkout no longer resolves to its own git dir, `:worktree_checkout_incomplete` for a checkout git never finished (it has no index), and `{:worktree_list_failed, reason}` when git cannot list the repository's worktrees. An empty directory already at the path is created into.

**Orphaned slot entries.** A run-slot holder or waiter whose run is absent or terminal is released at boot, on its own project's `run_slots:<project_id>` stream. When that cleanup fails, the failure count is stored durably (`RunSlotRecoveryAttempted`, command `run_slots.recovery_attempt`, one budget per run across holders and waiters) and capped by the same 5-restart backoff as the agent crash-recovery loop: attempts 1 to 5 are retried at later boots, the sixth consecutive failure records the entry `exhausted` and boot skips it from then on. `GET /api/queue?project_id=<id>` and `foreman_queue_status` list a project's entries in `orphan_recovery`: `[{run_id, kind, attempt, outcome, reason, elapsed_since_boot_ms}]` with `kind` `slot_release` or `waiter_remove` and `outcome` `failed` or `exhausted`; `[]` when there are none. There is no operator verb to re-arm an exhausted entry. An entry leaves the list when a cleanup finally succeeds or its holder or waiter leaves the stream by another route, which also clears its count: so "recorded at 3 failures, fails again, is at 4" holds only while the entry stays in the slot stream.

**External effects.** Four side effects outside the event store are recorded in the idempotency store under a key `effect:<class>:<run_id>:<identity>` (written `started` before the effect, settled after it): `branch_push` (a `git push` of the run branch; identity the head branch), `pr_create` (`gh pr create`; identity `<head>:<base>`), `task_provider` (a provider `claim`, `complete`, `fail` or `reopen`; identity `<op>:<issue_id>`, [Task-provider enablement](#10-task-provider-beads-enablement)) and `pr_comment` (the PR report comment, Phase 1 PR 7; identity `<head>:<digest>`; repeatable and never blocks or cancels a run: see "PR report comment" under Required checks below). A crash between the write and the settle leaves the key `ambiguous`. The boot sweep asks the class's reconciler what really happened (`git ls-remote` for a push, `gh pr list --state all` for a PR, a read of the issue for the provider, a list of the PR's comments for a report comment: done only for the token user's own comment carrying the matching marker) and acts on the verdict:

| Verdict | Result |
| --- | --- |
| `not_done` | `recovery.outcome` `effect_retried`; the effect may run again when the resumed run reaches it |
| `done` | the run is **blocked** with reason `effect_already_done` |
| `unknown` (including a check that fails or times out) | blocked, `effect_outcome_ambiguous` (the boot sweep only: an on-demand scan leaves the key undecided and the run running, see the limits below) |
| a class with no reconciler | blocked, `effect_class_unregistered` (fail closed) |

Exception: a `pr_comment` key (the PR report comment) never blocks a run. For that class a `done` or `unknown` verdict marks nothing and the key is skipped, and the effect may be run again (a comment is repeatable); only `not_done` decides the key like any other.

A blocked run has status `blocked`, the reason code as its `failure_reason`, and `recovery` `effect_blocked` naming the class, key and verdict (`done`, `unknown`, `unregistered`). Its key is marked unresolved, and the effect is refused (`... NOT run: ... is unresolved (see foreman_doctor, Unresolved effect keys)`) until an operator resets the run. Look at the real state first (the remote branch, the PR on GitHub, the issue in the tracker), fix it by hand if it needs it, then `foreman run reset --id <run-id>`: the marker is lifted when the restarted run next reaches that effect, and the effect then runs again. A task-provider `reopen` is the exception: repeating it is harmless, so its key is never marked.

`foreman doctor` lists the keys nobody has resolved: its `effect_keys` check is titled `Unresolved effect keys: N`, with the store line and one `<class> run=<id> status=<run status> key=<key> key_status=<started|ambiguous> decision=<not_done|none> writer=<alive|dead|none>` line per key (`status` is `not_found` when the run has no projection, `unknown` when it cannot be read; the last three fields are explained below). While the keys can be listed the check is `ok` whatever the count, so the count never affects `foreman doctor --strict`. When the store does not answer the check is a `warn` titled `Unresolved effect keys could not be read`, and `--strict` fails on that warning (any `warn` does). The same lines appear in the `foreman_doctor` MCP output ([MCP tool integration](#9-mcp-tool-integration)). The list is by key, whatever its run's status: Phase 0 has no command that resolves or clears an ambiguous key of a completed, cancelled or deleted run.

Since Phase 1 PR 2 each key line also carries `key_status=<started|ambiguous>` and `decision=<not_done|none>` (`started` keys are listed too), and the doctor output has a `✓/✗ Phase 1 gating: durable store ...` line next to the store line: a gating action refuses when the key store is not durable (`:require_durable_store_for_gating`, on in prod, off in dev and test; since Phase 1 PR 4 the gating action is a `project update` or `register` that sets `required_checks`, refused `{:store_not_durable, note}`, HTTP 422). A non-boolean value of that switch is read as on and shows as a `✗` line. Since Phase 1 PR 3 each line ends with `writer=<alive|dead|none>`: the state of the process that stamped the `started` key (`alive`: a scan will not orphan the key; `dead`: the next scan does; `none`: the key carries no stamp, because it was written before the stamp existed).

**Durability and its switches.** Effect keys survive a restart only when the idempotency store is repo-backed. That needs `config :foreman_server, :jido_ecto, enabled: true` (read at server start, `application.ex`) and a database URL in `JIDO_CHECKPOINT_DATABASE_URL`; the default is off in dev, test and prod. Without them the store is ETS-only: the server logs an error at boot and emits `[:foreman_server, :idempotency, :key_store, :not_durable]`, the doctor store line reads `✗ idempotency store is not durable ...`, effect keys vanish at a restart and crash recovery cannot reconcile effects. The same line says `configured but unreachable` when the repo is set but does not answer. `FOREMAN_JIDO_ECTO_ENABLED` is not a switch: it appears only in a comment in `config/prod.exs` and no code reads it, so set the config key.

Limits you should know about:

- An **undecided** key (`started`, or ambiguous with no `decision`) is **refused**, not repeated, since Phase 1 PR 2: `Effect.run` and `Effect.preflight` return `{:error, {:effect_undecided, key}}` for every class except a task-provider `reopen`, and each refusal asks the sweep to scan again (an on-demand scan, as opposed to the boot sweep). The scan decides it: a `not_done` verdict writes `decision: "not_done"` first (the effect then runs once, consuming it), any other verdict blocks the run, except an `unknown` verdict (a `gh` or network call that failed or timed out) from an on-demand scan: that leaves the key undecided, so it stays refused, marks nothing unresolved and does not block the run; the next refusal or the boot sweep asks again, and only the boot sweep blocks a run on `unknown`. A `started` key records its writer (the server incarnation and the process that called `Effect.run`: `writer_incarnation`, `writer_pid`). The scan marks a stamped key `ambiguous` only when that writer is dead (it belongs to an earlier incarnation, or its process is gone), whatever executor its run has now, and never while the writer is alive; so after an executor is killed mid-effect and the run resumes, the successor's refusal triggers a scan that orphans the dead writer's key and decides it. A key with no stamp (written before the stamp existed) keeps the older rule: it is orphaned only when its run has no live executor, and its successor stays refused until that run ends or the server restarts. A writer that hangs forever keeps its key undecided. Read from the source and tests, not observed on a live run. Bead `foreman-ulg5y.3.14` (residual cleanups) stays deferred.
- A verdict on a **terminal or absent run** cannot block it: it is logged and counted, the key stays ambiguous, and the doctor lists it. A key whose status changed between the listing and the read (re-marked `started`, completed or failed) is skipped, not blocked, and so is a key that settled before the sweep could mark it unresolved (since Phase 1 PR 4 all four key writers, marking a key completed, failed, ambiguous or unresolved, are compare-and-set and leave a settled key as it is: a jobsite's or crash recovery's own outcome write that finds the key already settled keeps the settled outcome).
- **Keys of a terminal run.** The sweep decides such a key: `not_done` lets the next operator Create PR run the effect once. A `done` or `unknown` verdict leaves the key refused (`{:effect_undecided, key}` before the sweep decided it, `{:effect_unresolved, key}` after it); the operator's Create PR still works when GitHub already has the PR at the local tip (it is adopted through the lookup), but no command clears a `branch_push` key whose verdict is `done` or `unknown` on a terminal run. The `pr_create` reconciler asks `gh pr list --head <branch> --base <base> --state all --json url,number,state,isCrossRepository --limit 100` in the key's checkout: no PR, or only forks' PRs (a fork's PR of the same branch name is never the run's), is `not_done`; ANY PR of this repository in any state (a merged or closed one too, and one with another head: the key holds no tip to compare) is `done`; a full list of 100 with none of this repository's, or an answer that is unreadable or incomplete, is `unknown`. So a same-repository PR on another head reads `done` for the sweep, while the operator's Create PR (which looks up the expected head) refuses it `{:pr_lookup_mismatch, url, expected, actual}` and does not adopt it: close or align that PR. The decision is written before its audit event; if the audit event (`effect_retried`) is rejected or fails it is not retried, and the sweep counts it `audit_failed`, so the audit trail can miss one event while the decision stands. `branch_push` and `pr_create` keys stay keyed by branch and base; only the new `pr_comment` key carries the head SHA. See the exit record's gap G-02 and G-23.
- A key holding a status the store never writes is never settled or marked: the boot sweep **blocks** its run without an unresolved marker (the reason is the verdict's), and `Effect.run` and `Effect.preflight` refuse the effect with `{:effect_check_failed, {:unexpected_status, status}}` and leave the key as it is. Read from the source, not observed.
- After a reset of a run blocked `effect_already_done`, the effect runs again against a world that already moved. Since Phase 1 PR 2 `gh pr create` is preceded by a lookup: AutoPR, the operator's Create PR and PhasePR adopt an open PR whose head is the local tip instead of creating one (a PR on another head is the typed `:pr_lookup_mismatch`, a closed or merged PR in PhasePR is `:matching_pr_closed`, a lookup that fails is `:pr_lookup_failed`). A provider `claim` on an issue already `in_progress`, a `complete` on one already `closed` and a `fail` on one already `blocked` are expected to be rejected. This is read from the source, not observed.
- A refused primary-repository PR (its key unresolved) is logged at error and the run completes with no record on the run; secondary repositories do record a failure.
- A non-zero `gh pr create` exit marks the key `failed` unless a second lookup then finds an open PR at the local tip, which is adopted and settles the key `completed`; GitHub's refusal of a duplicate open PR covers the rest, not a closed one.
- A timed-out `git ls-remote` or `gh` call is abandoned; an OS process stuck in connect may not be signalled.
- A task-provider claim's assignee check does not work as intended (bead `foreman-6vlx6`). `br update --claim` takes no actor and assigns its own default assignee. With an `actor` configured, the reconciler compares the issue's assignee with that actor, so a genuine claim can read `unknown` and block the run. With no actor configured (the shipped `actor: nil`) the check is skipped and any `in_progress` assignee reads `done`, including a claim someone else made, which blocks a run that is not terminal with `effect_already_done`. Reopen is attributed to the newest run of the task by last event, not the one that claimed it.
- The operator dashboard offers Reset only for failed, stuck and needs-recovery runs (a paused run has Resume), so a blocked run is reset with `foreman run reset` or `POST /api/commands`.

### Agent command assets

`foreman commands` generates agent-native Foreman shortcuts for Claude Code plus copyable generate-only assets for Pi/OMP, Codex, and OpenCode. The assets were thin shell wrappers over `foreman task create`, `foreman run submit`, `foreman run list`, `foreman run get`, and `foreman task get`; the `task create`/`task get` wrappers are REMOVED (TRD-018, 2026-09-13) along with the CLI verbs they wrapped, so those two generated shortcuts now fail with an "unknown command" error until the generator is updated. The `run submit`/`run list`/`run get` wrappers are unaffected. Generated files inherit `FOREMAN_API_URL` and `FOREMAN_API_TOKEN` from the shell that runs them instead of embedding secrets. An agent that Foreman launches does not inherit the server's credentials (`FOREMAN_API_OPERATOR_TOKEN`, `FOREMAN_API_TOKEN`, `FOREMAN_API_SEAT_TOKEN`, `SECRET_KEY_BASE` are unset in its environment), so an asset run inside such an agent needs a credential passed to it explicitly.

Common commands:

```bash
foreman commands inventory
foreman commands generate --agent all --output ./foreman-agent-commands
foreman commands install --agent claude --scope project
foreman commands validate
```

The `task create`/`task get` agent-command shortcuts above are removed
along with the CLI verbs they wrapped (TRD-018) — there is no longer a
generated task-creation shortcut, "later approval" step, or `--trd-path`
flag. Use `foreman run submit` or the generated `foreman-run-submit` asset
for one-step ad-hoc execution; drive `implement-trd`/`implement-trd-beads`
work through Beads as described above instead.

Support states:

| Agent | Native install | Behavior |
|---|---|---|
| Claude Code | Project-local verified | Writes Markdown slash-command files under `.claude/commands/foreman` by default; existing files require `--force`. |
| Pi/OMP | Generate-only by default | Prints/writes copyable Markdown and an unsupported-native-install reason because the native command path/format is not verified here. |
| Codex | Generate-only | Prints/writes copyable Markdown and marks native install unsupported until a stable native contract is verified. |
| OpenCode | Generate-only | Prints/writes copyable Markdown and marks native install unsupported until a stable native contract is verified. |

## 2. Operator API surface

(The separate `/api/jobsites` surface was retired; see §11.)

All external domain mutations go through `POST /api/commands`. The
operator allowlist is a single list, `ForemanServer.CommandGateway.operator_types/0`
(`POST /api/commands` accepts every type on it except `inbox.send`, which is
gateway-only: it is sent by the MCP tool `foreman_inbox_send` and has no HTTP
route). The list is exactly:

- Projects: `project.register`, `project.update`, `project.environment.set`,
  `project.archive`, `project.reactivate`, `project.pause`, `project.resume`,
  `project.adopt`, `project.repo.add`, `project.repo.remove`
- Tasks: `task.create`, `task.approve`, `task.retry`, `task.update`
- Runs: `run.cancel`, `run.pause`, `run.resume`, `run.remove`, `run.reset`,
  `run.steer`, `inbox.send` (MCP `foreman_inbox_send` only)
- Merge gate (operator-only): `merge_approve`, `run.pr.merge`, `run.pr.retry`, `run.pr.waive_evidence`. (Voiding a
  stale approval, `run.pr.rehold`, is a system command sent by the server itself: it is on
  no allowlist, and it can only ever make the gate stricter.)
- PR watching: `run.pr.fix_ci`, `run.pr.address_comments`,
  `run.pr.resolve_conflicts`, `run.pr.watch_stop`, `run.pr.watch_start`,
  `run.pr.create` (merge is deliberately not among them)
- Threads: `thread.resolve`, `thread.reopen`
- Coordinator: `coordinator.message`, `coordinator.restart`
- Schedules: `schedule.create`, `schedule.update`, `schedule.pause`,
  `schedule.resume`, `schedule.delete`
- Approvals and questions (accepted alongside the list above):
  `tool.approve`, `tool.deny`, `question.answer`

System-only commands are never on the allowlist: `run.steer.consume`, `run.steer.deliver`,
`run.steer.undeliver`,
`schedule.mark_fired` / `schedule.skip_fire`, the `coordinator.append|turn.*|action.record`
family, `review.record` and the PR observation commands.

`CommandController` derives or verifies `aggregate_id` before calling
`CommandGateway`. The expected form is `<prefix>:<id>` (`task:<task_id>`,
`run:<run_id>`, `project:<project_id>`). A mismatched supplied
`aggregate_id` is rejected before the aggregate handles the command.

Response shapes:

- Success: `201` with `{"status": "accepted", "result": {..., "replayed": false}}`. `result.replayed` is `true` when the `command_id` was already recorded: the recorded event is returned and nothing is applied again, even if the aggregate changed since (a client that derives deterministic ids, like the CLI, can re-send an earlier `A` after `B` and get `replayed: true`).
- Refused command type: `403` with `{"error": "command_not_allowed", "type": "..."}`.
- Malformed envelope: `400` with `{"error": "invalid_envelope", "reason": "..."}`.
- Optimistic-concurrency conflict: `409` with `{"code": "version_conflict", "current_version": N}`.
- Project archive blocked by active runs: `409` with `{"code": "project_has_active_runs", "run_ids": [...]}`.
- Aggregate did not answer in time: `504` with `{"code": "command_timeout", "aggregate_id": "...", "command_type": "...", "timeout_ms": N, "retryable": true}`. The command may still be applied; re-send it with the same `command_id` (an applied command comes back with `replayed: true`).
- Domain rejection: `422` with `{"error": "...", "detail": ...}` or `{"error": "..."}`.

Other ingress paths are separate:

- Workflow install/remove: `POST /api/admin/workflows/install` and
  `POST /api/admin/workflows/remove`.
- Webhooks: `/webhooks/github` (HMAC-signed; see
  [PR creation and merge reconciliation](#pr-creation-and-merge-reconciliation)),
  `/webhooks/external_trigger` and `/webhooks/operator/ingest` (both currently
  unauthenticated — do not expose them beyond a trusted network).
- MCP: `/mcp` (also stdio; see [MCP tool integration](#9-mcp-tool-integration)).
- Dev-only dashboards: `/debug/*` (dev env only).
- Bearer-token guarded dashboards (every env): `/dashboard` for the Jido live dashboard and `/dashboard/runs` for operator run management.

Read endpoints are projection-only:

- `GET /api/runs/{id}` returns `{run: ...}` with stringified keys, or
  `{error: "run_not_found", run_id: "..."}` with `404`. Every projected
  run carries `pr_url` — the URL of the PR the run opened, or `null`
  when Foreman recorded none. `GET /api/runs` carries the same field on
  each listed run.
- `GET /api/tasks/{id}`, `GET /api/projects`, `GET /api/projects/{id}`,
  and `GET /api/queue?project_id=<id>` (the one project's own run-slot queue; 422 `project_required` without `project_id`, there is no machine-wide queue view) expose corresponding projections. `GET /api/queue?project_id=<id>`
  returns `project_id`, `limit`, `running_runs`, `waiting_runs`, `running`, `waiting` and `orphan_recovery` (the boot
  cleanup budget of that project's orphaned slot entries; `[]` when none, see
  [Restart recovery and external effects](#restart-recovery-and-external-effects)).
- Schedules: `GET /api/projects/{project_id}/schedules` returns
  `{ticker: "running"|"disabled", schedules: [...]}` (the Scheduled tab's data;
  MCP `foreman_schedule_list`; CLI `foreman project schedule list`). Schedules
  are written with the `schedule.*` commands above.
- Threads: `GET /api/projects/{project_id}/threads` (filters `status`,
  `door=workflow|jobsite`, `limit` 1..500, default 100) and
  `GET /api/threads/{id}` (`run:<run_id>` or `jobsite:<jobsite_id>`) unify
  tasks, runs and jobsites. Fields: `id, door, project_id, task_id, title,
  status, branch, repo_path, pr_url, last_report {verdict, summary, at},
  provider_session_id, resolved, steering, run_ids, created_at, updated_at`.
  `steering` is always `"pause_resume"`, the guaranteed fallback (a live claude/pi
  phase takes a steer in-session first; see Steering below); `resolved` is `true` after `thread.resolve`
  until `thread.reopen`.
- Thread actions: `POST /api/threads/{id}/stop` (`run.cancel`; HTTP 410
  `jobsite_retired` for a legacy jobsite thread), `POST /api/threads/{id}/steer` (`text`, optional `message_id`,
  `resume`; 202, 409 `not_steerable` for a terminal thread),
  `POST /api/threads/{id}/rereview` (re-run an `undetermined` review; 202, 409
  `not_reviewed|not_rerunnable|already_running`, 422 `archive_unusable`, 503
  `analysis_disabled`; CLI `foreman thread rereview`). Operator commands
  `thread.resolve` / `thread.reopen` (events `ThreadResolved` /
  `ThreadReopened`) are sent through `POST /api/commands` or
  `foreman thread resolve|reopen`; resolving is a disposition flag and never
  stops a run.
- Thread transcript: `GET /api/threads/{id}/transcript?after=&limit=` pages
  structured turns; `GET /api/threads/{id}/stream?after=` is the SSE tail.
  Caveat: the workflow transcript comes from the bounded `run_logs` tail, so
  `omitted_entries` > 0 / `truncated: true` means older output was dropped;
  jobsite turns have no timestamps and jobsite threads have no operator turns
  (jobsite resume prompts are not persisted as events).
- Thread lookup: `GET /api/projects/{project_id}/threads/find?q=&external_id=&branch=&pr=`
  (MCP `foreman_thread_find`) ranks exact `external_id`, branch and PR matches
  above conservative text matches (suggestions only; resolved/deleted threads
  are never text matches). It is read-only and never starts a run.

#### Steering v1 and thread housekeeping

**Live steering (claude, pi).** A phase run by `claude` or `pi` is started with streaming
input. `run.steer` writes your message into that running session: the provider queues it
and takes it after the tool call in flight (no interrupt, no pause, same provider session,
no phase boundary). The run records `RunSteerDelivered` (written), then `RunSteerConsumed`
with `delivery: "live"` when the agent took it. If the session already closed its input,
no agent is running, or the provider has no streaming input, the steer falls back to the
pause/resume flow below. A steer the run ends without taking (it completed or failed
first) is recorded `RunSteerUndelivered` with the reason, listed under the run's
`undelivered_steering`, and shown in the thread transcript; it is never dropped silently.
Disable with `config :foreman_server, :live_steering, enabled: false`.
A live run's CLI exits only when its input closes, so Foreman closes the CLI's input at the
first terminal event (a turn the provider failed included). A CLI still alive for
`live_exit_grace_ms` after its input closed (`provider_config`, a positive integer in
milliseconds, default 10000) is stopped and the run finishes from what it recorded, with a
`live_exit_grace_expired` provider event in the run's events.
A `pi` extension dialog (what an `ask` tool raises: a `select`, `confirm`, `input` or `editor` request) has no one to answer it
in a phase, so Foreman cancels it on pi's input at once: the agent's `ask` returns as cancelled and it decides for itself,
instead of the phase waiting for ever. Each one is recorded as a `ui_request_cancelled` provider event in the run's events
(`ui_request_unanswered` when the answer could not be written to a running pi process).

Pause/resume flow. `run.steer` queues a
`RunSteerQueued` event (durable, idempotent per `message_id`); the run is
paused (the executor commits partial work while it unwinds) and resumed with
the message appended to the next phase prompt. When that prompt is built the
system-only command `run.steer.consume` appends `RunSteerConsumed`, so the
message is injected once and survives a server restart.
`run.steer.consume` is deliberately not operator-allowlisted. A legacy jobsite
thread cannot be steered (HTTP 410 `jobsite_retired`).

Terminal threads with no PR are resolved automatically after a period of
inactivity by `ForemanServer.Threads.IdleResolver`:

```elixir
config :foreman_server, :threads,
  idle_resolver: true,           # start the resolver (default true)
  idle_resolve_after_days: 7,    # idle period (default 7)
  sweep_interval_ms: 3_600_000   # sweep period (default one hour)
```

### Project Overview

`GET /api/projects/{project_id}/overview` (query `include_resolved=true|false`,
default false; `resolved_limit` 0..200, default 20) answers "what needs me?".
The body has `project_id`, `groups`, `counts`, `attention`, `truncated`, `tabs` and
`generated_at`. `groups` has six string keys, each a list of thread cards
(newest first): `ready_for_review` (PR open and merge gate pending with evidence that does not block it, or a
completed thread with a `met`/`partially_met` review and an open PR),
`waiting_on_you` (pending approval or question, blocked/stuck, failed, PR
conflict, plain pause, review `not_met` on an open PR, or failing CI on an open PR: reason `ci_failing`, from the E9 PR watch's `checks_state`, even while the merge gate is pending; or an outstanding CHANGES_REQUESTED review (reason `changes_requested`) or an unresolved review thread (reason `review_threads`) on an open PR, from the same watch's `review_decision` and `thread_ids`; conversation comments alone do not count because they have no resolved state; when CI is failing too the reason stays `ci_failing` and the review reason shows once CI clears; all of them clear on the next PR observation after the review is resolved; or, since Phase 1 PR 8, reason `evidence_blocked`: an open PR whose merge gate is pending but whose approval evidence is `ineligible` or `unknown`, so an approval would be refused; it lists under `waiting_on_you` instead of `ready_for_review`), `working`, `landing`
(merge approved, PR still open), `idle` and `resolved` (flag, PR merged or
closed, cancelled). `attention` is `{needed, count, reasons}`: needed when
`waiting_on_you` or `ready_for_review` is non-empty. An unknown project is
`404 project_not_found`. Only the newest 500 threads of a project are
classified; `truncated` is `true` when the project has more, and `counts`,
`attention` and `groups` then leave out the older (least recently updated)
threads. The `attention` on project payloads covers the same 500-thread window.

`tabs` carries `pull_requests`, `library` and `scheduled`, each `{available, rows}`. `pull_requests` has one row per PR, so a run that opened a PR in two repositories shows both (a row of a non-primary repository's PR also carries its `repo_id`; the primary repository's row has none, and a single-repository run is unchanged).
`scheduled` is `{"available": true, "rows": [...]}` with one row per non-deleted
schedule of the project, the same DTOs as `GET /api/projects/<id>/schedules` (a
project with no schedules has an empty list; a failing read model reports the tab as
unavailable with an `error`, never as an empty list). The three tab names are built
in: a custom `tab_providers` entry may not register `pull_requests`, `library` or
`scheduled` (two providers naming one tab make the overview fail loudly).
`GET /api/projects` and `GET /api/projects/{id}` gain `attention` and
`attention_count`; the MCP read tool `foreman_overview` returns the same
overview for one project, or one attention line per active project (with
`counts` and the same `truncated` flag) without
`project_id`. Pending approvals and open questions feed `waiting_on_you` (see
[Needs you: approvals and questions](#needs-you-approvals-and-questions)). When a PR merges, `Overview.MergeResolver` resolves its thread
automatically (reason `pr_merged`; a thread you reopened after the merge stays
open, also when a late PR update re-reports the merge). A run that opened a PR in several repositories is read over all of them: a failing check on another repository's open PR keeps the thread in `waiting_on_you` (`ci_failing`, with Fix CI offered for that PR) after the primary's PR merged, and the thread resolves only once no PR of any repository is still open. **Merging remains an operator action** (`merge_approve`, then
`run.pr.merge`): no overview or MCP surface can merge or approve; cards only
carry the text hint `operator: foreman run approve-merge/merge`.

### Operator run dashboard

Open `/dashboard/runs` with the same bearer token accepted by the browser dashboard guard: `Authorization: Bearer <token>` or `?token=<token>`. The route fails closed with `401 unauthorized` when the token is missing, wrong, or `:api_bearer_token` is unset. `/dashboard` remains the separate Jido live dashboard.

The run dashboard lists projection-backed runs (each row shows the run id, its task or `ad-hoc run` label, a status chip, workflow, current phase and PR marker), phase status, durable worker logs, and read-only change evidence. Status chips colour known statuses (for example `needs_recovery` and `failed` are red); a status the page has no colour for is shown in the warning colour so it is noticed rather than looking like `completed`. Logs are read from `ProjectionStore.run_logs/1`; server `Logger` output is not copied into run logs. Missing worktrees, branches, bases, or PR evidence show explicit unavailable states rather than shelling into private paths.

Since Phase 1 PR 8 the Pull requests tab of the project Overview and the thread pane show, for each PR, an approval evidence block (hidden when the status is `off`): the status, the risk level (marked stale when it is for another head), the report status, whether a waiver applies, the reason codes that block approval, the waived codes, the findings and the risk rationale, and a report delivery failure. A thread whose pending gate is blocked says "Approval blocked: the PR's evidence is ineligible or unknown" (card reason `evidence_blocked`); if the read model cannot be read the pane says "PR evidence unknown", not "no evidence". The run dashboard's Reset action is enabled for failed, stuck, needs-recovery, blocked and paused runs. The dashboard cannot approve, waive or merge.

Deep links: `/dashboard/runs?run_id=<run-id>[&tab=summary|logs|changes|actions][&file=<path>]`.

- `run_id` alone opens that run's detail; an unknown or missing `tab` shows **Summary**.
- `tab=changes` opens the Changes tab. Each changed file is a link; `file=<path>` (the changed file's path relative to the repository) shows the **diff** of that file against the run's base — the `git diff` patch, not the file's contents — under "Diff of <path>". A patch over 24 000 bytes is cut with the notice "Diff truncated: showing N of M bytes". A path that is unsafe (absolute or containing `..`), not among the run's changed files, or whose diff cannot be read shows a typed message (not a safe path, not among the changed files, git unavailable, or timed out) instead.
- Git is only read once the page is connected; the plain HTTP render and the 2-second refresh never run `git` or re-read the diff.
- The token must be in the URL (`?token=<token>`) for a link opened in a browser; the file links keep `token=` only when the page was opened with one, so a page opened with an `Authorization` header produces links without it.

Run controls use the public command boundary:

- **Stop** pauses the run with `run.pause` and default reason `operator_pause`.
- **Resume** continues a paused run with `run.resume`.
- **Restart / Reset** uses `run.reset` only for eligible failed/stuck/recovery states.
- **Abandon** removes the run with `run.remove` and may trigger Foreman's existing cleanup path.
- Terminal **Cancel**, when exposed separately, is labelled Cancel and is not Stop.

Rejected commands display their typed/domain reason and keep the last known projection state visible. The page refreshes on a bounded timer and marks stale data if refresh fails.

## 3. Ad-hoc task dispatch (unified with the task path)

There is a single dispatch ingress: `task.create` (+ `task.approve`). A
task may carry a `prompt` and skip tracker/Beads issue creation entirely
by setting `provider_tracked: false`; setting `auto_approve: true` on
the same `task.create` call immediately approves and dispatches it, so a
caller gets one-call ad-hoc dispatch without a separate `task.approve`
round trip.

Example command envelope:

```json
{
  "type": "task.create",
  "command_id": "op-task-1",
  "aggregate_id": "task:adhoc-abc123",
  "payload": {
    "task_id": "adhoc-abc123",
    "project_id": "foreman",
    "task_type": "task",
    "workflow_type": "fix",
    "title": "Update docs/user-guide.md for issue #410",
    "prompt": "Update docs/user-guide.md for issue #410",
    "provider_tracked": false,
    "auto_approve": true
  }
}
```

Current behavior:

- `task_id` and `project_id` must be non-empty; `project_id` must refer
  to an existing, non-archived project.
- `prompt` is optional; when present it is written into
  `workflow_snapshot["input"]["prompt"]` at approval time and rendered
  into any `{{input.prompt}}` / `{{input.prompt_argument}}` command
  placeholders.
- `provider_tracked` defaults to `true` (matches every pre-existing
  tracker-backed task). Set it to `false` for ad-hoc dispatch: the task
  aggregate skips the synchronous Beads/tracker `create` call at
  `task.create` time, and `RunExecutor` skips claim/complete/fail
  callbacks during the run.
- `auto_approve` is consumed by the gateway only — it is never
  persisted on `TaskCreated`. On success, `CommandGateway` immediately
  dispatches the matching `task.approve` (deterministic `command_id`,
  so a retried `task.create` cannot mint a second approval) and returns
  *that* result to the caller, so the HTTP response carries
  `approval_id` and `run_id` alongside `task_id`.
- HTTP response is `201` with `{status: "accepted", result: ...}`. Treat
  this as acknowledgement; read `GET /api/tasks/{task_id}` and
  `GET /api/runs/{run_id}` for the stable projections.

## 4. CLI work and run commands

### `foreman run submit`

```text
foreman run submit --workflow <name> --prompt <text> --project-id <id> [--work-id <id>] [--backend <backend>] [--base-branch <branch>] [--auto-approve[=false]]
```

`foreman run submit` posts a `task.create` envelope with
`provider_tracked: false` and `auto_approve: true` (the default; see
`--auto-approve` below) — this is the CLI's
ad-hoc dispatch verb, unified onto the task path described above.

- `--workflow` is required. Workflow names are validated server-side by
  `Catalog.load/1`; there is no client-side allowlist.
- `--prompt` is required.
- `--project-id` is required and must name an existing non-archived
  project.
- `--work-id` is optional and is an alias for the minted task ID; the
  CLI generates `adhoc-<hex>` when omitted (minted client-side so the
  server's no-id `task.create` flow, which resolves the ID through the
  task provider, is never triggered for an untracked task).
- `--auto-approve[=false]` is optional and defaults to `true`.
  `--auto-approve=false` creates the task without approving or starting it
  (no `task.approve`, no run). A **seat** credential must pass it: the gateway
  refuses a `task.create` with a truthy `auto_approve` from a seat
  (`403 role_forbidden`; the approval is operator-only), after which an
  operator runs `foreman task approve <task-id>` (the `--work-id` you passed,
  or the minted `adhoc-<hex>`).
- `--backend` is optional. The CLI accepts `pi`, `claude`, `codex`, and
  `opencode`; it omits the field when the value is the default `pi`.
  This is a client-side readiness label only — see the caveat below.
- `--base-branch <branch>` is optional and captured at the protocol
  level only per
  [TRD-2026-80ba0665](TRD/completed/TRD-2026-80ba0665-branch-parent-resolution.md).
  The default parent branch is the operator's checkout, not `"main"`:
  `RunExecutor` records `git symbolic-ref --short HEAD` of the project
  checkout when the run's first phase starts, and AutoPR opens the PR
  against that branch. A detached checkout resolves to no branch at
  all, which is a logged error and no PR rather than a fallback. Use
  `gh pr edit <n> --base <branch>` to retarget a PR that needs a
  different base.

Backend caveat: `--backend` is a client-side value only — the payload
key is dropped by `task.create` (the aggregate builds its `TaskCreated`
payload explicitly field-by-field and ignores unrecognized keys), so it
never reaches admission. Current Jido Harness execution supports `pi`
and `claude` providers only; `codex` and `opencode` remain stale
CLI-accepted values until (if ever) a provider adapter is added for
them.

For arbitrary server workflow manifests (e.g. `implement-trd`,
`implement-trd-beads`), `run submit` cannot help — those need a
`--trd-path`, which it does not accept. `foreman task create
--workflow-type ...` followed by `foreman task approve` used to be
the way to run them; `task create` is REMOVED (TRD-018,
2026-09-13) and `task approve` now only approves tasks that
`run submit --auto-approve=false` created. Create a bead instead, with `--agent-context
'{"trd_path":"<project-relative-path>"}'` and a `--type` that maps to
the target workflow, then transition it to `status: open`;
BeadsWatcher reads `agent_context.trd_path` and dispatches the
internal `task.create` + `task.approve` pair automatically (a bead
missing a required `trd_path` is instead moved to `blocked` with an
explanatory comment).

### `foreman task approve`

```text
foreman task approve <task-id> [--approved-by <name>]
```

Approves (starts) an open task by posting a `task.approve` command with
`{"task_id": ..., "approved_by": ...}` (`--approved-by` defaults to
`operator`) and printing the JSON response (`approval_id`, `run_id`). It is
operator-only: with the seat token the server answers
`403 {"error":"role_forbidden","role":"seat","type":"task.approve"}`, which the CLI
prints and exits non-zero on. It is the second half of the seat workflow:
the seat runs `foreman run submit --auto-approve=false ...`, the operator then
runs `foreman task approve <task-id>`.

### `foreman task close`

```text
foreman task close <task-id>
```

Closes a stuck, failed or cancelled task row by posting the existing
`task.update` command with `{"task_id": ..., "status": "closed"}`. It is
operator-only: with the seat token the server answers
`403 {"error":"role_forbidden","role":"seat","type":"task.update"}`. There is no
`--reason` (the command has no reason field). **It closes the Foreman row only**:
the bead in the task provider stays blocked/failed, so `br close <id>` is still
needed. Closing the row does not stop a live run bound to it (use `foreman run cancel`). The `foreman_task_update` MCP tool (a gated write tool, allowed per agent) also accepts `status: "closed"` and dispatches `task.update` as the operator, so an agent granted that tool can close a row; "operator-only" here means the HTTP seat credential is refused.

### Task dependencies at approval

The guard behavior below describes the `task.approve` command, whether
issued by `foreman task approve`, or automatically by BeadsWatcher's
auto-approval.

A task may carry a `dependencies` list of other task ids. The internal `task.approve` command
refuses while any of them is not `closed`, reporting
`{:task_dependencies_unsatisfied, [{id, reason}]}` with **every** unsatisfied
dependency in declaration order — a status string, `:not_found` for an id with no
task, or `:malformed` for a non-string id or an empty string. `failed` does not
satisfy: the dependency is finished but did not produce the work the dependent
task needs.

An idempotent approval retry — re-sending the same `command_id` for an approval
that already committed — bypasses the check entirely, so a dependency that has
since been reopened cannot turn a succeeded approval into a reported failure.

The value must be a list. Since it is settable only through a raw JSON payload
(see below), `task.create` refuses a present non-list up front as
`{:invalid_envelope, :invalid_dependencies}` — omitting the field is still fine.
A malformed value stored before that validation existed refuses the approval as
`{:task_dependencies_malformed, value}` rather than being silently read as "no
dependencies".

This is a guard, not a scheduler. Nothing dispatches the task
automatically when its last dependency closes. BeadsWatcher dispatches
`task.approve` only once, at bead import (TRD-007), so there is
no automatic retry of approval after a dependency later closes;
`foreman task approve <task-id>` re-sends it by hand (as does the Herdr sidebar's `approve` button,
`ops/herdr-sidebar/`, sends `task.approve` through `POST /api/commands`
for a task that is still `open`, after a confirmation) — the same
category of gap as `task.retry` below. There is also no ordering or cycle detection.

The Go CLI has no `--dependencies` flag, so the field is settable only through a
raw `POST /api/commands` `task.create` payload, the same as `priority`. And
dependencies can only be set at creation: no `task.*` command adds one to an
existing task.

Before this guard existed the list was accepted, stored, and written onto
`TaskCreated` while nothing read it, so a task with unmet dependencies
dispatched immediately.

### `foreman task retry` — REMOVED (TRD-018)

`foreman task retry --id <task-id> [--reason <text>]` no longer
exists: TRD-018 (2026-09-13) deleted it along with `task create`/
`approve`/`get`. Invoking it now produces the CLI's standard "unknown
command" error, and no CLI replacement exists for retrying the
internal `task.retry` command — it remains internal-only. The guard
behavior it exposed is unchanged:

Use `task.retry` only for a task whose bound run is already terminal.
`CommandGateway` reads the task projection, verifies the bound run
exists, checks `terminal? == true`, requires matching `task_id`, then
attaches trusted terminal attestation fields (`acknowledged_run_id`,
`acknowledged_at`, `run_terminal_reason`). The Task aggregate then
clears run-bound fields and returns the task to `open`.

The retry is rejected when the task is missing, has no bound run,
references a missing run projection, references a run bound to another
task, or the run is not terminal. The one run with no projection that is
accepted is a run cancelled while it waited for a run slot (it never
started): the task's own acknowledgement of that run is the evidence.

For a task that came from a bead, `task.retry` (sent through `POST
/api/commands`) is the whole recovery. It returns the task to `open` with
no run bound, and `BeadsWatcher` approves it again on its next rescan of
that bead (a change to the Beads JSONL, or the 30 s backstop poll). That
approval has a command id of its own,
`beads-cmd:<project-id>:<bead-id>:auto-approve:retry-<n>` (`<n>` is the
task's `retry_count`), and the run id derives from it, so it starts exactly
one new run; the failed run's record is kept. The first approval of a
bead keeps `beads-cmd:<project-id>:<bead-id>:auto-approve`, and one
retry's approval delivered twice is still one approval. No `task.approve`
is needed afterwards. Re-opening the bead (`br update <id> --status=open`) after a
failed or cancelled run does the same without any API call: the watcher sends the `task.retry`
itself (id `beads-cmd:<project-id>:<bead-id>:retry-<n>`) and approves the retried
task, provided the bead line is newer than the failure (§7.2).

## 5. Task lifecycle

Task lifecycle is event-driven:

```text
open -> ready -> in_progress -> closed | failed
blocked -> ready -> in_progress -> closed | failed
```

Lifecycle details:

- `task.create` defaults status to `open`; the aggregate also
  recognizes `blocked` as a valid non-terminal task status.
- `task.approve` enriches the operator payload with trusted workflow
  data and moves an `open` or `blocked` task to `ready`.
- Dispatch requires `ready` plus bound `run_id`/`approval_id`; it emits
  `TaskDispatched`, moving the task to `in_progress`.
- Terminal execution emits `TaskExecutionCompleted` or
  `TaskExecutionFailed`. The task projection stores success as `closed`
  and failure as `failed`.
- A cancelled run settles its task too. Its executor stops without a
  terminal task command, so `run cancel` acknowledges the run on the task
  (`TaskRunTerminated` with `outcome` `cancelled`), which takes it from
  `in_progress` to `failed` (`failure_reason` `run_cancelled`) in the same
  event and leaves it bound to the run. A run that ends any other way is
  acknowledged without an outcome and its task keeps the status its
  executor gave it. A bead-backed task's bead is settled too: its executor
  stops without the provider's `fail`, so the acknowledgement of a cancelled run
  hands back the bead the run had claimed (`blocked`), as a failed run
  does. Left `in_progress`, the next boot reopened the bead and the watcher
  read that as the operator's retry (foreman-gxxd5).
- `task.retry` is only for a task still bound to a terminal run, or
  already `failed` by the terminal invariant or by a cancel. Success clears run-bound
  fields and returns the task to `open`; for a bead-backed task BeadsWatcher then
  re-approves it on its next rescan and a new run starts (§7.2); a task from
  another source needs a fresh `task.approve`.

Run projections use a separate, wider status vocabulary: `completed`,
`failed`, `blocked`, `deleted`, `stuck`, or `cancelled`, depending on
the terminal event.

## 6. Worker runtime and Overwatch

`ForemanServer.Overwatch` is enabled by default outside tests. Command
phases run through this path:

```text
RunExecutor -> Overwatch.start_phase/2 -> LaunchWorker -> JidoHarnessWorker
```

Current behavior:

- `RunExecutor` materializes the phase prompt, chooses the Jido Harness
  provider from the request context, builds the execution cwd/env, and
  calls `Overwatch.start_phase/2`.
- `LaunchWorker` starts the adapter, registers the worker pid with
  `Overwatch.Tracker`, emits `WorkerStarted` with sequence `0`, then
  sends the activation handshake.
- A newly reserved run can be admitted as `awaiting_worker`;
  `WorkerStarted` is the signal that moves the run to `in_progress`.
- `JidoHarnessWorker` runs `Jido.Harness` in a supervised task after
  activation, emits periodic `WorkerHeartbeat`, emits `WorkerExited` on
  normal completion, forwards normalized `{:ok, text} | {:error,
  reason}` to `RunExecutor`, then exits normally so the supervisor can
  clean up.
- The harness task is linked to the worker, so a task that crashes before
  returning a result takes the worker down with it. That is a worker crash,
  not a result: `Overwatch.Tracker` records `WorkerExited` when it sees the
  worker go, and the relaunch rule below applies.
- Worker relaunch is crash-only: a worker that finished the phase
  (`:normal`) or was torn down (`:shutdown`) ends the child, while a
  crashed worker is relaunched and counted by
  `Overwatch.CrashLoopDetector`.

## 7. Agent runtime and Jido Harness

The only bundled runtime adapter is the in-process
`ForemanServer.AgentRuntime.Adapters.JidoHarnessAdapter`. There is no
shell-out CLI adapter and no separate worker process — agent execution
happens inside the Elixir server.

Default runtime config:

```elixir
config :foreman_server, :agent_runtime,
  enabled: true,
  adapters: [ForemanServer.AgentRuntime.Adapters.JidoHarnessAdapter],
  agent_strategy: :react,
  agent_model: "auto"
```

The adapter routes through `ForemanServer.AgentRuntime.JidoHarness` and
the vendored `Jido.Harness` package. Supported upstream providers are
`:pi` and `:claude` (`JidoHarness.@supported_providers`).

Provider semantics:

- Requests default to `:pi` unless runtime context sets
  `provider: :claude`.
- A LiteLLM proxy is NOT a provider here: it is a model dispatcher
  reached *through* the `:pi` provider by declaring a model name the proxy
  serves. `:litellm` is not a valid `provider:` value — it returns
  `:unsupported_provider`. To route through a proxy, configure the provider
  entry with its `baseUrl` and an explicit `models` array in
  `~/.pi/agent/models.json` (the pi coding agent reads that file for custom
  provider definitions; pi 1.2.0 does not discover models from `baseUrl`
  alone) and reference one of its models, qualified, in `models.default`.
  Routing a proxy through `:claude` instead requires that endpoint to be
  configured on the claude side (`ANTHROPIC_BASE_URL` via the adapter's env),
  which `~/.pi/agent/models.json` does not affect.
- Unknown providers return `:unsupported_provider`.
- A selected but unavailable provider returns `:backend_unavailable`
  without falling back to another provider.
- `JidoHarnessAdapter.available?/0` checks whether either bundled
  provider is installed.

## 7.2 Model and provider selection

Each workflow YAML phase can declare a model at `phases[].models.default`,
which flows through `RunExecutor → base_context → JidoHarness → pi CLI
--model` flag. The phase model overrides the provider's built-in default
model. Example:

```yaml
phases:
  - name: assess
    prompt: assess.md
    models:
      default: minimax/MiniMax-M2.7
```
A phase may also declare `provider:` in its `context:` block to select
`:claude` instead of the default `:pi`. A model served by a LiteLLM proxy is
reached through the `:pi` provider with the proxy's model name, qualified
(`litellm-stack/smart_router` means pi provider `litellm-stack`, model
`smart_router`) — never `provider: :litellm`, which is not a provider (§7).

Foreman does NOT route model selection based on the model name itself —
it passes the declared model string verbatim to the selected provider's
command line. The operator decides which provider ships which model
via `models.json` configuration.

### Qualified model strings

When a phase declares `provider:` and `models.default` together, `models.default`
MUST be the qualified `"<upstream-provider>/<model-id>"` form the provider's own
catalog prints (e.g. `minimax/MiniMax-M2.7`) — not a bare vendor or model name.
A manifest that pairs a `provider:` with an unqualified `models.default` is
refused at load time, naming the phase index, the offending value, and the
expected shape; the two declarations would otherwise describe different things
and could never resolve to a catalog row. Declaring `models.default` alone, with
no `provider:`, stays legal and matches on the model column only.

**`provider: claude` is the exception.** The claude CLI takes a bare alias or model
id (`haiku`, `sonnet`, `claude-sonnet-4-5`) and rejects `<x>/<y>`, so a phase with
`provider: claude` must pin `models.default` as a bare value, the same form as the
project's `thread_model` for claude threads. A slashed value (`claude/haiku`,
`litellm-stack/smart_router`) is refused at load time with a message naming the
phase and the value; a proxy model is reached through `provider: pi`. Foreman still
never infers the provider from the model name, and passes the string verbatim.

```yaml
  - name: review
    provider: claude
    models:
      default: haiku
```

### Provider/model preflight

Before a run's first phase dispatches, every phase that declares a `provider:`
or a `models.default` is checked. Two of those checks are universal and one is
not: provider support (`:provider_unsupported`) and CLI presence
(`:provider_not_installed`) are evaluated for every declared provider, but the
live model-existence query is implemented for `pi` only — a `claude` phase
whose model the harness cannot load passes this preflight and fails later at
dispatch. A run that fails stops with zero dispatched phases and its terminal
reason is
`{:provider_model_preflight_failed, [%ForemanServer.Workflow.PreflightFailure{}]}`
— one struct per offending phase, carrying `phase`, `provider`, `model` and a
`class` that distinguishes four causes:

| `class` | Meaning |
| --- | --- |
| `:provider_unsupported` | not a provider Foreman supports |
| `:provider_not_installed` | supported, but its CLI is absent from this host |
| `:model_not_found` | the catalog was asked and answered: not present |
| `:catalog_unavailable` | the catalog could not be asked (timeout, non-zero exit, or `pi` missing from `PATH`) |

An unanswered query is never reported as an absent model — `:catalog_unavailable`
says "we don't know", `:model_not_found` says "it isn't there". The class lands
in the run record, so a failure is diagnosable from `foreman run get <run-id>`
without re-running the dispatch.

Each failure also carries `model_source`, the rule that produced the model string
that was checked: `:phase_declared` (the phase's own `models.default`) or
`:project_thread_model` (the project's `thread_model` filling a phase that declares
no model; the precedence is stated once, under "Model and effort precedence" in the
project settings section). It is part of the `failure_reason` text on both the run and
its task (e.g. `class: :model_not_found, model: "minimax/MiniMax-M2.7", model_source:
:phase_declared`), and the server's one-line summary of the refusal names the artifact
to edit: "the model comes from the phase's models.default" (fix the manifest) or "...the
project's thread_model" (fix it with `foreman project update --thread-model`). It is
absent when no model is involved, such as a bare `provider:` that is not installed.

A run that passes the preflight logs one `info` line per phase launch with the model
that phase was actually handed and why:

```text
RunExecutor <run-id> phase "<name>" model resolution: provider=pi model="<model>" source=<source> workflow="<name>" manifest="<path>"
```

(log metadata `operation: "run_executor.phase_model"`). `source` is `phase_declared`,
`project_thread_model`, or `provider_default` — neither is set, `model=nil`, and the
provider's own default applies. To answer "which model did this phase run with, and
which file decides it" for a past run, grep the server log for the run id and
`model resolution`; the same workflow name, manifest path and digest are on the run
itself (`foreman run get <run-id>`: `run.workflow_snapshot.workflow_name`,
`.manifest_path` and `.manifest_digest`; the run's top-level `workflow_name` and
`workflow_digest` are null). A refused run launches no phase, so it has no such
line; its record is the `failure_reason` above. None of this adds an event or changes a
persisted shape.

**The pi catalog is credential-gated.** `pi --list-models` lists a provider's models
only when pi can see that provider's credentials, and the preflight asks the question
with the SERVER process's own environment (`pi --list-models <model>`, 5 s timeout, no
per-project variables added). On the host this was verified on (pi 1.4.0),
`pi --list-models "minimax/MiniMax-M2.7"` lists rows from a normal shell but prints
`No models matching "minimax/MiniMax-M2.7"` when `MINIMAX_API_KEY` is not in the
process environment. A server started without the key therefore reports
`:model_not_found` for a model that exists on the host, and a key set with
`foreman project env set` does not help the preflight, because the catalog query never
receives project variables. Start the server with the provider's key exported, then
confirm with `env -i PATH="$PATH" HOME="$HOME" <KEY>=... pi --list-models
"<provider>/<model>"` that a minimal environment lists it.

### Network and skill preflight

Two more checks run at kickoff, for a fresh and a resumed run alike, in this order: the network policy, the provider/model check above, then the skill check, all before the task is claimed, a worktree is created or a phase starts.

**Network policy.** Every workflow run is a host run: the agent runs on the server host as the server user, which cannot enforce a project's `environment.network`. A project whose policy is anything but `default` (`none`, `allowlist`, or a stored mode Foreman does not recognise) is therefore refused, because a policy that silently does nothing is worse than an error. A project with no policy reads as `default` and proceeds. The run and its task fail with the terminal reason `{:isolation_unsupported, :network, :host_workflow}`, and `failure_reason` reads: `isolation_unsupported: this project requires a network policy (its environment.network is not default) that the host workflow door cannot enforce; run it on the docker jobsite door or set the project's network policy to default ({:isolation_unsupported, :network, :host_workflow})`. The server logs a warning with `operation: "run_executor.network_isolation_preflight"`. Either run the work on a docker jobsite, which enforces the policy, or `foreman project network set --mode default <project-id>`. **This is a breaking change**: a project that already had a `none` or `allowlist` policy, which workflow runs used to ignore silently, now has its workflow runs refused.

**Skill preflight.** For each phase still to run whose `command:` names a skill (`/skill:<name> ...`), Foreman asks whether the harness that will launch it can load that skill. The verdict is one of three:

| Verdict | Meaning | Effect |
| --- | --- | --- |
| `available` | found where the harness loads skills, in a user-scoped source no setting filters | none |
| `missing` | absence proven across everything the harness loads for this launch | the run is refused |
| `unverifiable` | anything else | the run proceeds; one warning per phase (`operation: "run_executor.skill_preflight"`) |

The check is fail-safe, and so it rarely refuses. Only `pi` on the host door is examined; `claude`, any other provider and the docker backend are always `unverifiable`. For `pi` it reads what pi 1.5.0's loader reads: the user skills directory (`<agent dir>/skills`, where the agent dir is `PI_CODING_AGENT_DIR` or `~/.pi/agent`), the project's `.pi/skills`, `~/.agents/skills` and each ancestor `.agents/skills` up to the repository root, the `skills` arrays of the user and project `settings.json`, and every declared package's `pi.skills`. A skill's identity is the `name` in its `SKILL.md` frontmatter (else its directory name) and one without a non-empty `description` is not loaded. `~/.foreman/skills` is **not** searched (pi does not read it; [Bundled skills](#74-bundled-skills)). A find in a project-scoped source (pi decides whether to trust the project at run time, for a worktree that does not exist yet) or behind a filter is `unverifiable`, never `available`. `missing` additionally requires that nothing was left unresolved and that no pi extension could contribute skill paths at run time: an extension source (a package's `pi.extensions`, an `extensions` directory or settings entry), a package that cannot be resolved, an unreadable `settings.json`, an unparseable `SKILL.md` or a glob the resolver cannot expand each make the verdict `unverifiable`. So **on a host with pi extensions, or packages that cannot be resolved, `missing` is not reached and the refusal fires only on a provably complete lookup, such as a clean pi setup.** A declared package that resolves cleanly does not by itself prevent `missing`. Other limits: absence is proven against the project checkout's working copy, not the worktree's base-ref content; the resolver mirrors pi 1.5.0 and a different pi may load more places; an unresolvable project environment makes the verdict `unverifiable`.

A refused run fails with the terminal reason `{:capability_preflight_failed, [%ForemanServer.Workflow.PreflightFailure{}]}`, one struct per phase with `class: :skill_not_found`, `phase`, `provider`, `backend` and `skill`. The `failure_reason` is that struct as text; the readable line (`phase "<name>": skill_not_found - the :pi harness cannot find skill "<skill>" in its skill directories on the :host_workflow backend`) is in the server log. It is a different tuple from `{:provider_model_preflight_failed, ...}`: a harness that is not installed on the default provider is reported by that one, not this. To recover, install the skill in a directory pi loads, or fix the name in the workflow, then re-dispatch as [below](#recovering-from-a-preflight-failure).

`config :foreman_server, :skill_home` is an optional key, unset in production: it names a home directory to read instead of the server user's `HOME` (agent dir `<home>/.pi/agent`) for hosts where the service user's home is not the one pi will use. A project's own `HOME` or `PI_CODING_AGENT_DIR` (set with `foreman project env set`) wins over it.

**What the launch enforces.** Each phase the host door starts records an `execution_profile`: `backend` (`host_workflow`) and, for `filesystem`, `network`, `credentials` and `cleanup`, a `{state, reason}` of `enforced` or `unenforced`, plus `skill` (`available` or `unverifiable`) when the phase names a skill. It is on the phase entry and `foreman_run_status`'s `current_phase.execution_profile`, and absent for a phase recorded before the field existed. It records, it does not enforce. On the host door all four properties are always `unenforced` with the reason: the agent runs on the server host (the `VfsIsolation` registry is not an enforcement point), the host cannot enforce `environment.network`, run-scoped credentials are not enforced, and `cleanup` is never a guarantee because the worktree is removed only on the executor's own finish paths (a crash leaves it; boot reclaims a worktree only for a terminal run with a clean checkout). The docker jobsite emits no phase events, so a jobsite has no recorded profile; its enforced boundary is the sandbox container's mounts.

**Refused on a resume.** A resumed run that had already claimed its task and is then refused (network, provider/model or skill) fails only the task execution, not the provider's `fail` effect, and the refusal path creates no worktree cleanup for it: the provider issue is left `in_progress` and the worktree retained. The boot reopen sweep is expected to reopen the issue at the next boot; this was read from the source in review, not exercised by a test.

### Recovering from a preflight failure

A refused run costs nothing to abandon: it dispatched no phase and created no worktree
or branch, and nothing about the bead or the failed run's history has to be discarded.

1. Read the cause: `foreman run get <run-id>` shows `failure_reason` (`class`, `phase`,
   `model`, `model_source`) and `task_id` (`beads:<project-id>:<bead-id>`).
2. Correct it where `model_source` points: edit the manifest's `models.default` (a
   qualified `<provider>/<model>` when `provider:` is set) and, for a bundled workflow,
   run `foreman init --force` to refresh the installed copy; or
   `foreman project update --thread-model <model> <project-id>`; or start the server
   with the provider's credential (above), add the provider to `models.json` (§7.3), or
   install the provider CLI / put `pi` on the server's `PATH` for the other classes.
3. Re-dispatch by re-opening the bead: `br update <bead-id> --status=open`. On its next
   rescan of the bead (a change to the Beads JSONL, or the 30 s backstop poll) the watcher
   sees a `failed` task whose bead is `open` with an `updated_at` after the failure, sends
   `task.retry` itself (`beads-cmd:<project>:<bead>:retry-<n>`) and approves the retried
   task under `beads-cmd:<project>:<bead>:auto-approve:retry-<n>`: exactly one NEW run, one
   per re-open. The guards: nothing happens while the run is active (`ready`/`in_progress`)
   or after it succeeded (`closed`); a bead that is not newer than the failure is not a
   re-open, so a bead whose runs fail instantly does not loop (it needs a fresh edit per
   retry); and the same re-open seen by two polls is one retry. Any edit of an `open` bead
   after the failure counts as a re-open (the Beads JSONL has no transition history). To
   retry without touching the bead, send `task.retry` to `POST /api/commands` instead
   (there is no CLI verb; `command_id` may be omitted, the server mints one); the watcher
   re-approves the returned `open` task on its next rescan. Do not also send `task.approve`:
   that would be a second approval for the same retry.

   ```bash
   curl -sS -X POST "${FOREMAN_API_URL:-http://127.0.0.1:4766}/api/commands" -H "Authorization: Bearer $FOREMAN_API_TOKEN" \
     -H 'content-type: application/json' \
     -d '{"type":"task.retry","payload":{"task_id":"beads:<project-id>:<bead-id>","reason":"fixed models.default"}}'
   ```

   `task.retry` is refused unless the bound run is terminal (§5). Watch `foreman run list`
   for the new run. The workflow is read from the catalog again at approval, so the
   corrected manifest is what the new run freezes.

Re-dispatch costs one new run record (a new `run-…` id, since the approval id is new)
and one new branch (`foreman/<task-id>/<run-id>` by default). The failed run keeps its
record and failure reason; it is not reused or reset.

## 7.3 pi provider configuration

Models served by a LiteLLM proxy are reachable through the `:pi` provider only
when pi itself knows the proxy — a provider entry in
`~/.pi/agent/models.json` (or `$PI_CODING_AGENT_DIR/models.json`):

```jsonc
{
  "providers": {
    "litellm-stack": {
      "baseUrl": "http://127.0.0.1:4000/v1",
      "api": "openai-completions",
      "apiKey": "<the proxy master key>",
      // pi 1.2.0 does not discover models from `baseUrl` alone: an omitted
      // `models` array is an EMPTY list, so name every model you intend to
      // reference or `pi --list-models` returns no rows for this provider.
      "models": [
        { "id": "smart_router" }
      ]
    }
  }
}
```

Without that entry, `pi --list-models <provider>/<model>` finds nothing, a
phase declaring e.g. `models.default: litellm-stack/smart_router` fails the
model preflight with `:model_not_found` (§7.2). The provider key is pi-side
configuration — it is NOT a Foreman `provider:` value; Foreman still runs the
`:pi` provider. See the pi coding agent docs for the full models.json schema.

The bundled `assess`, `prd` and `review` workflows run their pi review phases
with `provider: pi` and **no `models:` pin**, so the model is the project's
`thread_model` setting, else pi's own default. The bundled `fix` workflow is the
one exception: its `plan` phase pins `litellm-stack/anthropic/claude-opus-5` (a
strong model that writes `PLAN.md` and changes no code) and its `fix` phase pins
`litellm-stack/qwen-flash-next` (a fast model that implements the plan), both
through `provider: pi`. Those pins are specific to a host whose pi catalog has
the `litellm-stack` provider: on any other host the run fails the pre-phase-1
preflight with `model_not_found` (or `400 Invalid model name` at the proxy), so
edit or remove the two `models:` blocks in the installed `fix.yaml` there. A
bundled workflow should not pin any other operator-specific model; the allowed
pins are an explicit list in `bundled_workflow_models_test.exs`, so adding one
is a deliberate change. To use a proxy router model elsewhere, set the project's
`thread_model` (e.g. `litellm-stack/smart_router`, with that provider in
`models.json` as above) or pin `models.default` in your own installed copy.
After editing bundled workflows run `foreman init --force` to refresh the
installed copies.

Every phase agent Foreman launches is a supervised worker, not an interactive
session, so `RunExecutor.build_agent_launch/10` sets **`PI_SUBAGENT_CHILD=1`**
in the environment of every **pi** phase worker it starts (non-pi providers are
unaffected). pi itself does not read the variable (checked in pi-coding-agent
1.6.0): it is the convention `pi-subagents` uses to mark the child sessions it
starts, so only pi extensions installed machine-wide in
`~/.pi/agent/settings.json` that follow that convention scale back in a marked
session. `pi-advisor-flow` skips the parts that would take the model away from
Foreman: its `setExecutorModel` and `setThinkingLevel` overrides and its
model-select sync. `pi-subagents` goes further and registers nothing in a
child, so a Foreman phase agent has no `subagent` tool and none of that
extension's slash commands: it cannot delegate to pi subagents. Without the
marker, an advisor extension such as `pi-advisor-flow` silently replaces the
project's `thread_model` (and the phase's `models.default`) with the model
chosen in its own config, while the `model=` line in Foreman's log still shows
what Foreman resolved: Foreman records no effective model, so the override is
invisible there.
The marker is not a switch for the whole extension: `pi-advisor-flow`'s advisor
gates (`advisorPlanGate`, `advisorCompletionGate`, `advisorBlockOnBlocked`) are
not keyed on it, so a machine-wide advisor extension still asks a Foreman phase
to call `ask_advisor`, and its `ask_advisor` tool is still registered. Gate
behaviour follows that extension's own `enabled`/gate settings, not this marker
(Foreman's phase workers are launched with extensions enabled; only the
coordinator's own harness agents pass `no_extensions`). If you want advisor
gating off for Foreman workers, turn those gates off in the extension config.
The marker itself is not configurable: Foreman sets it on every pi phase
worker.

### 7.4 Bundled skills

Skills bundled at
`packages/foreman_server/priv/defaults/skills/<name>/SKILL.md` are installed to
`~/.foreman/skills/<name>/` by `ForemanServer.Skills.Installer`, which the
`ForemanServer.Workflow.Catalog` GenServer invokes from `init/1` at server boot. Every boot
it copies only the bundled skills not already present there, so a skill added to the bundle in
a later release reaches an operator who already has one installed, while an existing
`SKILL.md` is never overwritten — an operator edit survives restarts. To refresh an installed
skill after editing a bundled one, delete that installed directory (or the whole
`~/.foreman/skills` directory) and restart the server.

The bundle source is resolved at runtime through `Application.app_dir/2`, not through a
compile-time `__DIR__`, so a Mix release that ships `priv/` without the source tree still finds
its skills. When the install finds nothing to copy, the reason is reported rather than left as a
silent success: an absent bundle directory is `{:error, {:bundled_skills_missing, path}}`, a
`:source_dir` passed explicitly to `install/1` is `{:error, {:source_dir_missing, path}}`, and a
directory that exists but holds no skills is a plain `{:ok, :noop}`. Either error is logged at
`error` with the path that was looked in. The second code has no production caller today — the
boot hook resolves the bundle itself and no CLI flag or MCP tool sets a skills `:source_dir` —
so it exists for direct `Installer.install/1` callers and tests, and to keep the two causes from
collapsing into one if such a caller is added.

Two boundaries worth stating plainly: `~/.foreman/skills` is computed by
`ForemanServer.Skills.Installer.target_dir/1` and is NOT a directory the `pi`/`omp` CLIs scan
for skills. pi reads `<project>/.pi/skills` and `~/.pi/agent/skills`, and the CLI
(`packages/foreman_cli/cmd/foreman/agent_commands.go`) recommends the same: `.pi/skills` for a
project and `~/.pi/agent/skills` globally. `foreman init --force` refreshes workflows and prompts only,
never skills. A skill placed anywhere other than `~/.foreman/skills` is invisible to
`maybe_install/1`'s missing-skill check.

The run-time skill preflight ([Network and skill preflight](#network-and-skill-preflight))
relies on the first boundary: it never searches `~/.foreman/skills`, so a skill that exists
only there is not a skill the `pi` harness loads. The installer's output does not satisfy
the preflight.

`foreman-jobsite-template` is the bundled skill for authoring Remote Jobsite
scripts: it turns a natural-language description into a `Jobsite.Spec.from_json/2`
whitelist-compliant spec plus its `.exs` runner, and its `scripts/validate_spec.py`
checks the spec offline against the same key rules the server enforces.
`foreman jobsite template` (see [Remote Jobsite API](#remote-jobsite-api)) is its
deterministic counterpart: the server authors the script and prompt file from a
prompt and validates the spec with `Jobsite.Spec.from_json/2` itself, not a copy
of its rules.

## 8. Telemetry, OTel, LiteLLM, and Langfuse

Local stack topology:

```text
Foreman OTLP exporter -> ops/otel-collector -> Langfuse v3
                                            -> Lens (otlphttp/lens)
```

Defaults and env vars:

- Foreman OTel defaults to `http://localhost:4318` in `config/config.exs`.
- `devbox run up` starts `ops/otel-collector`, which listens on local
  `4318`/`4317` and joins the `litellm-langfuse-stack_default` Docker
  network.
- The collector forwards traces with `otlphttp/langfuse` to
  `http://langfuse-web:3000/api/public/otel`; the exporter appends
  `/v1/traces`.
- Langfuse v3 OTLP ingest requires HTTP Basic auth using
  `LANGFUSE_PUBLIC_KEY:LANGFUSE_SECRET_KEY`. Bearer auth with only the
  public key returns `403`.
- In production, set `OTEL_EXPORTER_OTLP_ENDPOINT` when
  `http://localhost:4318` is not the target collector/ingest URL.
- The collector also fans every trace out to Lens with `otlphttp/lens` to
  `http://lens:4318` (same Docker network; the exporter appends `/v1/traces`).
  Auth is a dedicated Lens tracing key in `LITELLM_TRACING_KEY` (from Lens Home,
  saved in the git-ignored `.env`, never a Lens admin or gateway secret);
  without it Lens answers `401` and only Lens delivery is affected (the
  `otlphttp/lens` exporter is always in the traces pipeline). The collector's
  `debug` exporter is at `basic` verbosity: it prints counts only, no span ids
  or attributes. To read a span's ids or attributes use the Lens UI (Attributes
  tab), or temporarily set `detailed`, knowing that this writes message text to
  the container log.
- App-side spans carry `gen_ai.agent.name = "foreman"`. The leaf spans
  (`jido.cmd`, `jido.llm`, `jido.signal`) are rarely on the normal path; each
  coordinator turn and each workflow agent phase is wrapped in a root span
  (`foreman.coordinator.turn`, `foreman.workflow.phase`, from
  `OtelSpanEmitter.with_agent_span/4`). A turn span carries the operator
  message(s) that triggered it (`gen_ai.input.messages`), the reply
  (`gen_ai.output.messages`) and the model (`gen_ai.request.model`); a phase
  span carries the rendered prompt the agent got (input) and its final reply
  text (output). Message text is capped at 8,000 characters, is redacted with
  the project's secrets before export, and goes to every trace backend behind
  the collector (Langfuse and Lens). Each coordinator turn is an `invoke_agent`
  root span with a child `chat <model>` span (`OtelSpanEmitter.with_chat_span/4`),
  which is what Lens needs to fill its Request tab; the token usage
  (`gen_ai.usage.*`) is on that child only, so it is counted once. Phases have
  only the root span: Pi/claude model calls of a phase run outside the BEAM, so
  a phase has no chat child span and no model or token counts.
  Status: verified in Lens (receipt `received:true`, agent `foreman`): the
  `foreman.coordinator.turn` span with its ids and its content (user message,
  reply, model), and `foreman.workflow.phase` with its step and jobsite ids.
  NOT yet seen in Lens: the child `chat <model>` span and the Request tab, token
  usage on it, and the phase span's rendered-prompt input and reply output.
- The test suite exports no spans: `config/test.exs` sets
  `traces_exporter: :none` (opt-in tracer tests used to ship spans to the live
  collector). An explicit `MIX_ENV` other than `test` (plain `mix test` already
  runs in `test`) uses the live dev exporter and does ship them.
- LiteLLM defaults to `LITELLM_ENDPOINT=http://localhost:4000`;
  `agent_model: "auto"` maps through `:jido_ai` model aliases to
  LiteLLM.

The server's own operational log is also written to
`~/.foreman/logs/foreman-server.log` (a mirror of the console output, rotated
at 10 MB keeping 5 files; configured by `config :foreman_server, :server_log`,
off under `MIX_ENV=test`). This is the server log, not per-run logs (those are
served by the MCP tool `foreman_run_get_logs`). The older
`~/.foreman/logs/<uuid>.*` files are from the retired Node.js daemon and are no
longer written.

Stored secret values are redacted from every log event by value, whatever key or text carries
them: a `:logger` primary filter (`ForemanServer.Observability.SecretValueLogFilter`) runs before
every handler, so the console, `foreman-server.log` and the SigNoz export are all covered. It
replaces any message that contains a stored secret value (every registered project's stored
secrets and secret-named env values, of 8 or more characters) with the redacted text
(`[REDACTED]`). The list is refreshed every `refresh_ms` (default 30 s) and right after a secret
is stored or deleted; configured by `config :foreman_server, :secret_log_filter, enabled: true,
refresh_ms: 30_000` (`enabled: false` removes the filter and its refresher). Limits: only the
message is rewritten, not log metadata; a value set by hand in the secrets directory, or a
secret-named env variable, is covered after at most one refresh interval; a value shorter than 8
characters, or a transformed copy of one (split, encoded), is not matched. This sits on top of
`config :phoenix, :filter_parameters`, which hides common free-text request params by key name.
Verified live on 2026-10-31 (`scripts/e2e/redaction_value_live.sh`, a real pi agent and coordinator)
with that by-name list reverted to `["password", "value"]`, so that only this filter protected the
log: the 22-character test secret had 0 hits in the server stdout log and in `foreman-server.log`
(11 before any fix); a 7-character secret, below the floor, still appeared once in each.

SigNoz operational logs are separate from the Langfuse LLM-trace path.
Foreman keeps Langfuse traces on `OTEL_EXPORTER_OTLP_ENDPOINT` and adds an
opt-in Phoenix Logger bridge for operational logs only:

- `FOREMAN_SIGNOZ_LOGS_ENABLED=true` enables the bridge.
- `FOREMAN_SIGNOZ_OTLP_ENDPOINT` points at the collector/SigNoz OTLP logs
  endpoint; default is `http://localhost:4318/v1/logs`.
- `FOREMAN_SIGNOZ_OTLP_HEADERS` accepts comma-separated `key=value` headers.
  Diagnostics report only endpoint host/port and never header values. Setting
  any header requires `FOREMAN_SIGNOZ_OTLP_ENDPOINT` to use `https://`; boot
  raises otherwise to avoid sending credentials over plaintext.
- `FOREMAN_SIGNOZ_LOG_LEVEL` defaults to `info` in production.
- Test config remains no-network: log export is disabled unless a test installs
  the capture exporter explicitly.
- `ops/otel-collector/signoz-logs.example.yaml` is a reference collector logs
  pipeline: OTLP receiver -> batch processor -> `otlphttp/signoz_logs`.

These four env vars are parsed once into `config :foreman_server, :signoz_logs`
in `packages/foreman_server/config/config.exs`.

Retention is enforced by SigNoz/storage, not Foreman. Use a 30-day default
retention policy for Foreman operational logs unless the deployment has a
stricter compliance requirement.

## 9. MCP tool integration

The server exposes an MCP endpoint at `/mcp` (HTTP, recommended) and via
`mix foreman.mcp.stdio` (stdio, for clients that spawn a child process).
Both transports share `ForemanServer.MCP.Dispatch`, so their tool sets
and behavior cannot diverge.

The HTTP endpoint is up whenever `config :foreman_server, :mcp, enabled: true` (the dev
config sets it), however the server was started (`mix phx.server`, `mix run --no-halt`, a
release); it does not depend on `PHX_SERVER` (`foreman-cnn1l`). Agents reach it with
`Authorization: Bearer <FOREMAN_API_OPERATOR_TOKEN>` (the operator token; the seat token is rejected; optional only under `allow_insecure_local: true` and only while no token is configured; dev no longer opts in, so dev needs the token);
`scripts/e2e/multi_repo_agent.sh` drives it from a real `claude` (see
[the live run](acceptance/multi-repo-agent-live-run.md)).

**Read tools** are always advertised: `foreman_doctor`,
`foreman_queue_status` (takes a required `project_id`), `foreman_project_list`, `foreman_project_get`,
`foreman_workflow_list`, `foreman_workflow_get`,
`foreman_workflow_validate`, `foreman_prompt_get`,
`foreman_run_get`, `foreman_run_status`, `foreman_run_get_logs`,
`foreman_run_get_events`, `foreman_run_get_activity`, `foreman_inbox_get`,
`foreman_task_list`, `foreman_task_get`, `foreman_project_settings_get`, `foreman_project_repo_list`, `foreman_usage_get`, `foreman_project_environment_get`,
`foreman_project_recommendations`, `foreman_thread_list`, `foreman_thread_get`, `foreman_thread_transcript`,
`foreman_thread_find`, `foreman_overview`.
The write-gated thread tools are `foreman_thread_stop` and
`foreman_thread_steer`.

- `foreman_run_status` returns a bounded status DTO from run and phase
  projections (`run_id`, `status`, `terminal`, `project_id`, `task_id`,
  `workflow_name`, `current_phase`, timestamps, `failure_reason`, `reason`
  (the admission refusal that deferred a pending run, else `null`), and the
  provider's own `provider_session_id` / `provider_sessions` once a phase's
  agent has reported one, and cumulative `usage` tokens and provider-reported
  `cost_usd`, `null` where unknown), plus `recovery`: the run's latest
  recovery record, or `null` ([Restart recovery and external effects](#restart-recovery-and-external-effects)).
  A run that is still waiting for a slot, or deferred by an admission refusal, has
  no run projection yet: the tool answers `status` `queued` (or `deferred`, with
  the refusal in `reason`) instead of NOT_FOUND.
  `current_phase` is the phase in progress (else the latest) with `phase_id`,
  `run_id`, `task_id`, `index`, `name`, `status`, `attempt`, timestamps,
  `failure_reason`, `latest_stall` and four recorded facts about its launch:
  `input_artifacts` (the artifact references the phase started from,
  `[{index, source_phase, path, sha256}]`; `[]` for phase 1, `null` for a
  phase recorded before the field existed), `context` (the standing context the
  launch delivered, [Standing context](#13-standing-context)),
  `execution_profile` (what the launch's backend enforces and does not,
  [Network and skill preflight](#network-and-skill-preflight)) and
  `prior_worktree_discarded` (`{name, path}` when a resume re-provisioned a
  worktree that may have held uncommitted work, else `null`).
- `foreman_queue_status` (requires `project_id`) returns that project's run-slot queue
  (`limit`, `running_runs`, `waiting_runs`, `running`, `waiting`) and `orphan_recovery`, the boot
  cleanup budget entries of the project's orphaned slot holders and waiters (same shape as
  `GET /api/queue?project_id=<id>`).
- `foreman_doctor` returns `output` (the provider readiness report, then the
  `Idempotency store` line and the `Unresolved effect keys` section, one line per
  ambiguous effect key: `<class> run=<id> status=<run status> key=<key> key_status=<started|ambiguous> decision=<not_done|none> writer=<alive|dead|none>`, plus, since Phase 1 PR 2, `started` keys and a `Phase 1 gating` line after the store line),
  `strict` and the structured `providers` rows. `strict: true` fails with
  `PROVIDER_MISSING` when a required provider is missing; the effect-key section
  never changes that. `GET /api/doctor` carries the same information as its
  `effect_keys` check ([Restart recovery and external effects](#restart-recovery-and-external-effects)).
- `foreman_run_get_logs` reads durable worker stdout/stderr events from
  `worker:<run_id>:<worker_id>` streams. Known runs with no output return
  an empty result; unknown runs return `NOT_FOUND`.
- `foreman_inbox_get` reads operator-facing run progress messages from the
  per-run inbox projection. Use it alongside logs/events/activity: inbox
  messages are agent-authored progress notes, logs are raw stdout/stderr,
  events are durable system facts, and activity is heartbeat/liveness data.

**Write tools** (`foreman_task_create`, `foreman_task_update`,
`foreman_task_add_comment`, `foreman_run_cancel`, `foreman_run_pause`,
`foreman_run_resume`, `foreman_inbox_send`, `foreman_workflow_put`,
`foreman_workflow_delete`, `foreman_prompt_put`, `foreman_project_settings_update`,
`foreman_project_pause`, `foreman_project_resume`, `foreman_project_memory_write`,
`foreman_project_memory_forget`, `foreman_schedule_create`, `foreman_schedule_update`,
`foreman_schedule_pause`, `foreman_schedule_resume`, `foreman_schedule_delete`) are unadvertised and refused unless
`allow_workflow_writes: true` is set in `:foreman_server, :mcp` config.

**Coordinator conversation tools.** `foreman_project_conversation` (read-only:
`project_id`, `after?`, `limit?` 1..200) returns the same page as
`GET /api/projects/<id>/coordinator/messages` (`messages`, `next_cursor`,
`has_more`, `truncated_before_seq`, `status`, `pending_messages`: the trigger
messages no completed turn has consumed yet; `status` is `idle` between two turns even
while one is pending, so a client has caught up only when `idle` AND `pending_messages: 0`). `foreman_project_message`
(`project_id`, `text`, `message_id?`) sends an operator message to the
coordinator; it is write-gated like the tools above, its source is always
`mcp` (the caller cannot choose it), and it is rate limited per project by
`config :foreman_server, :coordinator, mcp_messages_per_minute` (default 6;
beyond it the tool returns `RATE_LIMITED`). No coordinator tool can merge,
approve, archive, register, retry, cancel, reset or remove anything.

Coordinator HTTP routes (bearer token): `POST /api/projects/:id/coordinator/messages`
(`{text, message_id?, source?}` with `source` one of `cli|http|dashboard`, -> 202
`{message_id, seq}`; a repeated `message_id` is a no-op), `GET
/api/projects/:id/coordinator/messages?after=&limit=&wait_ms=` (long-poll, `wait_ms`
0..25000), `GET /api/projects/:id/coordinator` (status) and `POST
/api/projects/:id/coordinator/restart`. Errors: 404 `project_not_found`, 409
`project_archived`, 413 `message_too_large`, 422 `invalid_*`.

`foreman_project_settings_get` returns the same typed payload as
`GET /api/projects/<id>/settings` (`project_id`, `status`, `settings`, `limits`;
no env values). Project reads over HTTP and MCP replace `config.env` /
`config.environment` values with `"[redacted]"` (keys, `name`, `task_provider` (its
`database_path` for Beads, its `cwd` for Kata) stay visible). The write tools `foreman_project_settings_update`
(arguments: `project_id`, `goal`, `instructions`, `thread_model`, `thread_effort`,
`coordinator_provider`, `coordinator_model`, `coordinator_effort`,
`max_concurrent_runs`, `daily_thread_cap`, `coordinator_propose_before_start`,
`coordinator_max_active_threads`, `coordinator_reuse_threads`, `library_collect_produced`, `pr_auto_fix`, `notification_preference`, `pr_body_headings`, `clear`, `idempotency_key`; nothing
else), `foreman_project_pause` and `foreman_project_resume` dispatch the same
operator commands as the CLI, are refused unless `allow_workflow_writes: true`, and
report the server's error code (`instructions_too_long`, `project_paused`, ...).
Retries of `foreman_project_settings_update` with the same arguments and
`idempotency_key` are one command. `repo_allowlist` and `max_repos_per_run` are not
arguments of `foreman_project_settings_update` on purpose: they bound what an agent
may reach, so only the operator sets them (`foreman project update --repo-allowlist` /
`--max-repos-per-run`, or the workspace Settings form). No MCP tool can merge or approve.

`foreman_schedule_list` (read, always available) returns the same DTOs as
`GET /api/projects/<id>/schedules`; the five schedule write tools are described in
[Scheduled tasks](#122-scheduled-tasks).

**Project-workspace tools by area.** Overview: `foreman_overview`. Threads:
`foreman_thread_list|get|transcript|find` (read), `foreman_thread_stop|steer`
(write-gated). Memory: `foreman_project_memory_list|read` (read),
`foreman_project_memory_write|forget` (write-gated). Library:
`foreman_project_library_list|read` (read only; there is no agent write tool).
Approvals and questions: `foreman_approvals_list`, `foreman_questions_list`
(read only). PR watching: `foreman_pr_status` (read), `foreman_pr_fix` and
`foreman_pr_watch_stop` (write-gated; neither can merge). Usage:
`foreman_usage_get`. Setup: `foreman_project_recommendations`. The exact
advertised set, the write-gated subset and the rule that no tool merges or
approves are pinned by `test/foreman_server/mcp/tool_inventory_test.exs` and
`test/foreman_server/mcp/no_merge_tool_test.exs`.

`foreman_inbox_send` appends concise progress to the run inbox via the public
`inbox.send` operator command. It requires `run_id` plus a 1-2,000 character
`body`, accepts optional caller-stable `message_id`/`command_id`, and only
allows JSON-safe metadata keys `phase_id`, `worker_id`, `session_id`, and
`severity`. Prompts tell agents to send phase start, material milestone,
blocker, and phase completion notes when the tool is available, never secrets,
prompts, large logs, or command output; denial/unavailability must not block
work. Built-in `prd`/`fix` command phases receive the same guidance through a
worker `system_prompt` sidecar, so their slash-command prompt text stays
unchanged.

`foreman_task_add_comment` appends a structured Work Log comment to the task
provider issue bound to a run. It requires `run_id`, `workflow_name`,
`phase_name`, and a 1-2,000 character `description`; Foreman resolves the task
and provider issue server-side, composes the comment body, and does not accept a
Beads id, provider issue id, or raw body from the caller. Bundled prompts tell
agents to use it at phase start, material milestones, blockers, and completion;
denial/unavailability must not block work.

After editing bundled prompts or workflows, run `npm run build` if assets
need regeneration and `foreman init --force` to install fresh runtime
copies.

Tool call failures are JSON-RPC errors on the MCP transport with an integer
`error.code` and the typed reason in `error.data.code`. Wire codes: `-32602`
(`INVALID_PARAMS`, `missing_or_invalid`), `-32601` (`METHOD_NOT_FOUND`),
`-32001` (`UNAUTHORIZED`), `-32003` (`POLICY_REFUSED`), and `-32000` for every
other domain failure, so distinct outcomes such as `schedule_deleted` and
`schedule_not_found` share `-32000` and clients MUST branch on `error.data.code`.
The catch-all is a known limit: the typed code lives only in `data.code`.

- `foreman_task_list` lists all tasks, optionally filtered by
  `project_id` and canonical `status` (`open`, `ready`, `in_progress`,
  `blocked`, `closed`, `failed`). It supports `limit` (default 100, max
  500) and `offset` (default 0), and returns `{tasks, total, limit,
  offset, next_offset}`.
- `foreman_task_get` returns the full projection for one task.
- `foreman_task_update` updates mutable task fields (`title`,
  `description`, `priority`, `status`). Requires `task_id` and at
  least one field to update.
- `foreman_run_cancel` dispatches `run.cancel` with `run_id` and
  `reason`; the dispatched agent, including its OS-level process, is
  killed via `RunControl`, and the run's task is settled `failed`; the issue
  the run had claimed is handed back (a Beads bead goes `blocked`). A run
  still waiting for a run slot has no agent to kill: it is removed from
  the waiting list and its task acknowledged and settled the same way
  (see `run cancel` above).
- `foreman_run_pause` dispatches `run.pause` with `run_id` and `reason`,
  interrupting the current phase after committing its partial work and
  leaving the run resumable.
- `foreman_run_resume` dispatches `run.resume` with `run_id`, re-entering
  the run at its first non-completed phase.


## 10. Task-provider (Beads) enablement

A project links to a task tracker by setting a `task_provider` block in
its project config (`provider:` + `config:`). The binding key depends on the
provider: `database_path` for the Beads JSONL/db (required for Beads only),
`cwd` for Kata (see
[Kata task provider](#kata-task-provider-setup-and-operation) at the end of this
section). `bv`/`br` remain the only writers of the Beads store from
outside Foreman; see the "Per-DB Beads lease" section of `docs/lessons/architecture-and-events.md` for the
write-serialization guarantee Foreman itself provides once a run is admitted.
Everything below this paragraph up to the Kata subsection describes Beads.

- **Atomic `task.create`.** For a project with a configured `:create`
  provider, `task.create` mints the Bead and emits `TaskCreated`
  together (`ForemanServer.Aggregate.Actor`'s four-stage pipeline); the
  Bead id comes back as `external_id`. `foreman task create` is
  REMOVED (TRD-018, 2026-09-13); recover the Bead id via `GET
  /api/tasks/:id` instead of CLI stdout output. A project without a
  `:create` provider takes the no-op path: no Bead, no `external_id`.
- **Inbound sync.** Set `config :foreman_server, :start_beads_watcher?,
  true` to run one `BeadsWatcher` per registered project, rescanning its
  JSONL from scratch on every fs event/poll (relying on the projection
  store for dedupe, not a byte-offset cursor) and dispatching
  `task.create` for Beads Foreman doesn't yet own.
  **Dispatch partitioning via label gate (opt-IN).** By default, only Beads
  tagged with the `"foreman-exec"` label dispatch to Foreman; all others skip
  and route to external processors. Operator workflow: `br update <bead-id>
  --add-label foreman-exec` to include in Foreman dispatch (never `--labels`,
  which is an alias of `--set-labels` and replaces all existing labels); omit the label to
  route externally (default). Labels are Beads-native; use `br show <id>
  --json` to verify a bead's labels before claiming. A bead whose `labels`
  field is absent, or is a list without `"foreman-exec"`, routes externally
  without blocking; a `labels` field that is present but not a list —
  including an explicit `null` — is malformed (absent and malformed are
  distinct causes) and must be fixed manually before it is scanned again.
  The skip branches emit
  `[:foreman_server, :task_provider, :beads, :watcher, :label_gate, :skipped]`
  telemetry (reasons `:no_labels` / `:not_foreman_exec`). A malformed `labels`
  field is counted under the pipeline's existing `...:watcher, :malformed`
  event rather than a bespoke one, tagged with its cause in that event's
  `reason` metadata (e.g. `{:labels_not_a_list, "foreman-exec"}`). Every
  malformed path in the watcher — bad JSON, blank prompt, an absent
  `issue_type` (reason `:issue_type_missing`), an unusable one (`null`, `""`, a
  number, a list or a map: reason `{:issue_type_unusable, "<inspected value>"}`),
  missing bead id, malformed labels — funnels through that one event, so the
  event name is the malformed total and each cause stays queryable. All carry
  the watcher's configured `project_id`, and the outcome is logged once per
  line at `info`.
- **Which bead types dispatch.** After the status gate (only `status: open`) and the
  label gate, a bead dispatches only if some workflow manifest names its `issue_type`
  in `task_types:`. `foreman doctor` (`GET /api/doctor`) answers this in one row,
  `workflows.bead_types`, derived from the installed manifests and `br`'s built-in types
  (`task`, `bug`, `feature`, `epic`, `chore`, `docs`, `question`), never from a list kept
  by hand: `ok` with `dispatched: bug -> fix, feature -> prd, ...; held (no workflow
  maps them, so a labelled bead of these types is never dispatched): chore, docs, ...`,
  and `warn` only when no workflow maps any type (`foreman doctor --strict` stays green
  on a stock install, where several types are held by design). `br` also accepts custom
  type strings; the row names a custom type only once a manifest maps it, so a custom
  type that no manifest maps is held without being listed. The categories are:
  *dispatched* (mapped); *held* (labelled, open, but no manifest maps the type: the bead
  is never touched, is re-evaluated on every poll, and is reported as the `:unmapped`
  outcome, counted as `lines_unmapped` on
  `[:foreman_server, :task_provider, :beads, :watcher, :replay_completed]` and emitted
  on `[:watcher, :status_gate, :skipped, :unmapped_type]`); and *not Foreman's* (no
  `foreman-exec` label, so it never reaches the type check). `:transient` now means
  only that a dispatch itself failed and will be retried; it no longer covers an
  unmapped type. To dispatch a held type, add it to a manifest's `task_types:` and run
  `foreman init --force`: the next poll dispatches the bead, with no edit to the bead.
- **Orphan janitor.** Set `config :foreman_server,
  :start_beads_orphan_janitor?, true` to run `BeadsOrphanJanitor`,
  which closes Beads whose matching Foreman task never landed or
  already terminated, after a grace window.
  Review gap beads (`foreman-gap`) that no task has been created for yet are
  never closed; one that is never dispatched stays open until an operator acts.
- **Health check.** `ForemanServer.CLI.DoctorTaskProvider.run/1`
  (dispatched via `ForemanServer.CLI.run(["doctor", "task_provider"])`)
  reports per-project provider health as one JSON line per project: for Beads
  projects the `br` probes and the janitor's cached `orphan_backlog` counters,
  for Kata projects the Kata section described in
  [Kata task provider](#kata-task-provider-setup-and-operation). It is **not
  currently wired to the Go CLI**: `foreman doctor` (`GET /api/doctor`) is a
  different, server-wide command that has no task-provider rows, and there is
  no `doctor task_provider` case in
  `packages/foreman_cli/cmd/foreman/main.go`'s dispatch table, so
  `foreman doctor task_provider` does not report this. Invoke the Elixir module
  directly (e.g. from an `iex -S mix` session in `packages/foreman_server`)
  until that wiring exists.
- **Effect keys of provider state changes.** A task-provider `claim`, `complete`,
  `fail` and `reopen` is a keyed external effect (class `task_provider`, key
  `effect:task_provider:<run_id>:<op>:<issue_id>`; the claim's key also records the
  claiming `actor` when one is configured). If a restart interrupts one, boot
  reads the issue back and compares its status with the two the call moves
  between (claim: `open` to `in_progress`; complete: `in_progress` to `closed`;
  fail: `in_progress` to `blocked`; reopen: `in_progress` to `open`); anything else,
  including a provider that cannot answer in time, blocks the run
  `effect_outcome_ambiguous`. A `reopen` key is never marked unresolved: repeating
  it is harmless. See [Restart recovery and external effects](#restart-recovery-and-external-effects).
- **Remediation.** `foreman task retry` is REMOVED (TRD-018,
  2026-09-13); see §4 for what's unchanged internally and what isn't.
  Never mutate the provider issue by hand while Foreman still owns
  it.

### Kata task provider: setup and operation

Kata (the `kata` CLI, <https://katatracker.com>) is a second task provider
(provider id `kata`, contract version `kata.capabilities.v1`), validated against
`kata` v0.23.0. Foreman runs `kata` as a subprocess in the project's directory;
it never opens Kata's database or talks to its daemon directly. A project
selects its provider with the `task_provider` block: Beads is bound by a
database file (`config.database_path`, storage scheme `sqlite`), Kata by a working
directory (`config.cwd`, storage scheme `cli_process`). The routing, the
project-registration preflight and the run executor read whichever key the
provider's declared `storage_scheme` names; none of them recognises a provider
by name. The Beads watcher and orphan janitor are Beads-only: the server starts
neither for a Kata project.

**1. Install `kata`.**

```bash
brew install kata                                       # macOS
curl -fsSL https://katatracker.com/install.sh | bash    # Linux
kata --version                                          # confirm it is on PATH
```

**2. Bind the workspace.** In the repository the project will use:

```bash
cd /srv/foreman/project-123
kata init        # writes .kata.toml; see `kata init --help` for --project and the agent-hook flags
```

**3. Register the project.**

```bash
foreman project create \
  --id project-123 \
  --path /srv/foreman/project-123 \
  --task-provider kata
```

- `--path` must be absolute (the CLI refuses a relative one with
  `--task-provider=kata`). It is sent as the project's `task_provider`:
  `{"provider": "kata", "config": {"cwd": "<the absolute --path>"}}`. There is no
  `database_path`, `KATA_HOME` or `kata_home` in the payload.
- `--task-provider-database-path` is rejected for Kata. It remains required, and
  must be absolute, only for `--task-provider=beads`.
- On registration the server checks that `config.cwd` is an absolute, existing
  directory; otherwise the project is left unrouted with reason `:cwd_missing`,
  `:cwd_not_absolute` or `:cwd_not_found`.

**Switching an existing project.**

```bash
foreman project update --task-provider kata project-123
```

The CLI reads the project's registered path from the server
(`GET /api/projects/<id>`) and sends it as `config.cwd`; it refuses, and sends
nothing, if the project cannot be fetched or the registered path is not
absolute. On the server, `project.update` keeps a stored `config` when the
provider is unchanged and the request carries no `config`; when the provider
changes (or none was stored) the request's `config` must carry the new scheme's
key, otherwise the update fails with `{:missing_or_invalid, :cwd}` (to Kata) or
`{:missing_or_invalid, :database_path}` (to Beads). No value is derived or
defaulted. A request that carries a `config` replaces the stored block
atomically, so the Go CLI (which always sends `config` for Kata and for Beads)
rewrites it.

**Verify with the health check** (see "Health check" above for how to invoke
it): each Kata project yields one JSON line, shaped like

```json
{"project_id":"project-123","healthy":true,"provider_id":"kata",
 "contract_version":"kata.capabilities.v1",
 "kata_version":{"exit_code":0,"stdout":"kata v0.23.0 ..."},
 "warnings":[],
 "sample_list":{"outcome":"ok","issue_count":1},
 "schema_validation_failures":[]}
```

(Key order is not significant; `kata_version.stdout` is the trimmed
`kata --version` banner.) It runs `kata --version`, then `kata list --limit 1
--json` in the project's `cwd`, and requires the output to be an object whose
`issues` is an array. An unhealthy report carries an `error` with `code`,
`message`, `hint`, `exit_code`, `stderr_byte_count` and `redacted_fields`
(stderr text is never reported). Failures: `CWD_MISSING` (the project has no
`config.cwd`), `PROVIDER_MISSING` (`kata not installed`, or `kata --version
failed`), a Kata or runner error from either probe, or a `sample_list` payload
that is not shaped like a listing (reported under `schema_validation_failures`,
with no `error`). Warnings never change `healthy`:

| `warnings[].code` | Meaning |
| --- | --- |
| `KATA_VERSION_OUT_OF_RANGE` | the installed version satisfies none of `accepted_kata_versions` |
| `KATA_VERSION_UNPARSEABLE` | the `kata --version` banner does not start `kata v<semver>` |
| `KATA_VERSION_REQUIREMENT_INVALID` | an `accepted_kata_versions` entry (or the whole value) is not a valid requirement |

`accepted_kata_versions` is a list of Elixir `Version.match?/2` requirement
strings under `config :foreman_server, :task_provider` (shipped default
`[">= 0.19.0"]`); absent or empty means no range is configured. It is read only
by the doctor: the adapter itself accepts any `kata` that answers `--version`,
and an out-of-range version is a warning, not an unavailable provider.

**Operator semantics.**

- **Kata owns claim state.** Foreman claims with one atomic `kata claim <ref>
  --if-unowned`; a task another actor owns is `CLAIMED_BY_OTHER`, which is not
  retryable. Kata errors reuse the existing task-provider error codes
  (`CLAIMED_BY_OTHER`, `VALIDATION_FAILED`, `SCHEMA_VALIDATION_FAILED`,
  `BR_TIMEOUT_QUEUE`, ...), so existing handling applies.
- **No orphan scan.** Foreman never scans Kata for orphans or stranded claims. A
  claim stranded by a crashed run is released by the operator: inspect with
  `kata list --status all` (`--status` takes only `open`, `closed` or `all`) and
  `kata status <ref>` (owner, your actor, claim hold), then clear it with
  `kata unassign <ref>`. `kata reopen <ref>` alone does not clear the owner,
  `kata claim <ref>` takes it over, and `kata audit closes` replays recent
  closes. Boot reconciliation's orphan-reopen pass deliberately skips Kata
  projects (it never reopens a Kata issue) and logs one info line per project
  at boot: `BootReconciliation skipping project "<id>": provider "kata" is
  authoritative for claims (operator triage only)`.
- **On failure** Foreman reopens the task, comments the failure reason, and
  releases its own claim (`kata unassign --expect-owner <actor>`). If another
  actor owns the task it writes nothing and reports `CLAIMED_BY_OTHER`. The
  comment carries an idempotency key, so a retried failure does not repeat it.
  A run the operator cancels after it claimed the issue is handed back the same
  way (the comment reads `run cancelled`), so a cancel does not strand the claim.
- **Closing needs typed evidence.** `kata close --done` is refused without it,
  so Foreman attaches only evidence it can vouch for: a commit SHA or typed
  evidence entries when the completion carries them, otherwise the run's
  artifact path as `reviewed-paths:<path>` when that file exists. With none of
  these the close is refused with a `VALIDATION_FAILED` error and `kata` is
  not called. Foreman's default close message
  (`foreman-run:<run_id>:<artifact_path>`) is padded to Kata's 40-character
  minimum; a custom message must itself be at least 40 characters.
- **Concurrency.** At most 4 `kata` subprocesses run at once per project working
  directory; a call that gets no slot within 30 s never starts a process and
  fails with the retryable `BR_TIMEOUT_QUEUE`. The limits are the
  `max_in_flight` and `timeout_ms` keys under `config :foreman_server,
  :task_provider`.

Telemetry: `[:foreman_server, :task_provider, :kata, :subprocess, :spawned]`
(one event per `kata` subprocess, carrying its OS pid only),
`[:foreman_server, :task_provider, :registry, :invalid_capabilities]` (a provider
whose capability map the registry refused) and
`[:foreman_server, :task_provider, :claim, :lost]` (a claim the provider refused
twice, which fails the run before any agent is dispatched; this applies to every
provider, Beads included).

## 11. Jobsite: scripted agent runs

The separate "jobsite" dispatch path (`/api/jobsites`, `foreman jobsite template`, jobsite scripts, the
`foreman-jobsite-template` skill) was retired; its worthwhile capabilities now live in runs
(`docs/plans/retire-jobsites.md`).

- **PR fixes are follow-up runs.** `foreman run fix-ci|address-comments|resolve-conflicts` (and the `pr_auto_fix`
  policy) record a system-only `run.followup.request`. The Dispatcher admits that run through the same admission as
  every run, so it respects the project's run slots (a fix can **wait** in the project's own queue when its slots are full), the project's run limit and
  daily thread cap, and pause/archive. The run has no task and mints no Bead. It attaches to the PR's head branch
  (fast-forward only, never force), runs the run's agent (provider, model, approval mode, and its provider session
  when it can resume at the same working directory) and pushes only that branch. `config :foreman_server,
  :followup_runs, enabled: false` is the kill switch (a fix then finishes as `failed`).
- **Sandboxed runs.** A workflow may declare `sandbox: docker` (workflow level, beside `worktree:`): every phase's
  agent runs in the docker sandbox with the project's network policy. Single-repository runs only. PR fix runs use
  Docker by default; `FOREMAN_PR_FIX_SANDBOX=host` additionally needs `FOREMAN_PR_FIX_ALLOW_HOST_SANDBOX=true`
  (the retired `FOREMAN_JOBSITES_ALLOW_HOST_SANDBOX` is read as the same switch).
- **History is kept.** Jobsites that ran before the retirement stay readable (threads, overview, usage, review
  archives). A jobsite still open at server start is failed with code `jobsite_retired` (worktree and branch stay on
  disk); stopping or steering a thread of that door answers HTTP 410 `jobsite_retired`.
- **Dropped.** The remote jobsite API and templates, prompt-to-template generation, `merge_into`, the
  iteration loop (`completion_signal`), `foreman_client`, `FOREMAN_JOBSITES_ALLOW_REMOTE_START` and
  `FOREMAN_JOBSITES_AGENT_ENV_ALLOWLIST`.
- **Rollback.** The first recorded follow-up request writes event keys (`RunFollowUpRequested`,
  `PrFixStarted.fix_run_id`) that an older build cannot decode: after it, rolling back to a build without them is not safe.

## 12. Project memory

Each project has durable memory that every agent thread can read and write, like a project notebook.

- **Location.** `<project path>/.foreman/memory/`: `MEMORY.md` (a generated index, one `- [name](name.md) - description` line per topic, sorted) plus one `<name>.md` file per topic. A topic file may start with a `<!-- description: ... -->` line; that is the hook shown in the index. Names match `^[a-z0-9][a-z0-9_-]{0,63}$` (`memory` is reserved). `.foreman/.gitignore` gets a `memory/` line automatically; other `.foreman` files stay tracked.
- **Caps.** 64 KiB per topic (after redaction), 200 topics, index at most 200 lines / 25 KiB. Violations are rejected with `content_too_large`, `too_many_topics` or `index_full` and leave disk untouched. Configurable under `config :foreman_server, :project_memory`.
- **Redaction.** Bearer tokens, `api_key=`/`token=`/`password=`/`secret=` values, private-key blocks and the project's secret values are replaced by `[REDACTED]` before anything is written. "Secret values" means every value of 8 or more characters in the project's secret store (whatever its name; shorter stored values such as `1` or `ok` are not matched by value, so they cannot rewrite ordinary text; log redaction still covers them) plus the values of `config.env` / environment variables whose names look secret, matched by value, so a stored `DB_URL` is redacted from topic content, the description / index line and hand edits alike. Content is never stored in events; the event log (`ProjectMemoryWritten` / `ProjectMemoryForgotten` on `project_memory:<id>`) keeps only name, description, sha256, size, redaction count and author.
- **Durable facts only.** For content of 200 bytes or more (`min_guard_bytes`; shorter content skips both checks), log dumps (more than half of the non-empty lines identical, checked only when there are at least 4 non-empty lines) and secret-heavy pastes (more than half the bytes redacted) are rejected with `content_not_durable`.
- **Agents** use the MCP tools `foreman_project_memory_list`, `foreman_project_memory_read`, `foreman_project_memory_write` and `foreman_project_memory_forget` (the last two need `allow_workflow_writes`). Their descriptions carry the guidance: save decisions, conventions, gotchas and project-wide preferences; never task progress, logs or secrets; list before writing and update instead of duplicating; forget facts that became false.
- **Operators** can view, edit and delete through `GET|PUT|DELETE /api/projects/:id/memory[/:name]` and the CLI:

```
foreman project memory list <project-id> [--format json]
foreman project memory read --name conventions <project-id>
foreman project memory write --name conventions --description "How we work" --file notes.md <project-id>
foreman project memory forget --name conventions <project-id>
foreman project memory sync <project-id>
```

- **Hand edits and drift.** Editing `.foreman/memory/*.md` in an editor is fine. `POST /api/projects/:id/memory/sync` (or `foreman project memory sync`) compares file hashes with the audit index, re-redacts the edited content and records each difference as an operator-authored write or forget. A second sync reports nothing.

## 12.1 Project library

Each project can hold a **library**: files and folders that every agent thread can read, like Claude's project knowledge. Agents never write to it directly.

- **Location.** `<project path>/.foreman/library/<entry_id>/files/...` plus an `entry.json` per entry. Only `.foreman/library/` is gitignored (added to `.foreman/.gitignore` on first use); `.foreman/Dockerfile`, `.foreman/bead.exs` and `.foreman/pi-models.json` stay tracked. The bytes never enter the event log: `ProjectLibraryAdded` / `ProjectLibraryReplaced` / `ProjectLibraryRemoved` carry metadata only.
- **Limits (mirroring Claude).** At most 100 files per add and 480 MB per file, and at most 512 MiB in total per add (one request: `upload_max_bytes`; the CLI refuses a larger plan before uploading and the HTTP route answers a body over the cap with 413 `upload_too_large`; the workspace upload form enforces the same cap). A folder add takes the first 100 eligible files (sorted path order) up to 200 MB total, skipping hidden files and directories, `node_modules`, symlinks and files over 30 MB; at most 10 folders per project. Every skipped file is reported back with a reason (`hidden`, `node_modules`, `symlink`, `not_regular`, `over_30mb`, `folder_file_cap`, `folder_byte_budget`), never silently dropped. All limits are under `config :foreman_server, :library` and `GET /api/projects/:id/library` reports them in `limits`.
- **Read-only delivery.** Agents on both doors get `FOREMAN_LIBRARY_PATH` when the library is non-empty: the absolute host directory for workflow runs and host-sandbox jobsites, and a read-only bind mount at `/library` for docker jobsites. Nothing is copied or linked into the worktree (Foreman commits the whole worktree). On the host, files are `chmod` read-only, which is advisory because agents run as the same user; the docker mount is the real guarantee.
- **Standing context.** The library index (entry names, kinds and file lists) is a "Project library" section of the standing context (see [Standing context](#13-standing-context)); file contents are never inlined.
- **Thread-produced files (opt-in).** With `foreman project update --library-collect-produced <project-id>`, each completed phase's artifact and the run's session-archive `analysis.md` / `diff.patch` are registered into one `produced-<run_id>` entry, idempotently per path and content, within `produced_max_files_per_run` (100) and `produced_max_bytes_per_run` (50 MB), and only from the run's own directories. Off by default because registering every run's output clutters the library. Copied files are not redacted: they are agent output with the same exposure as the run's git branch.
- **Operators** use the CLI (`foreman project library list|add|replace|remove`, see the CLI reference) or the HTTP endpoints `/api/projects/:id/library`. **Agents** use the read-only MCP tools `foreman_project_library_list` and `foreman_project_library_read` (files up to 1 MiB per read).

## 12.2 Scheduled tasks

A project can own **schedules**: a prompt, a workflow and a timetable. Each time a
slot falls due the server creates one task in the project (id
`sched-<schedule_id>-<slot>`, `slot` = unix seconds) and, unless the schedule says
otherwise, approves it so the normal dispatcher runs it. Scheduled tasks are ad hoc
(`provider_tracked: false`): no Beads issue is created per fire.

```bash
foreman project schedule create --project-id myproj --name "Daily triage" \
  --cron "0 9 * * 1-5" --prompt "Triage new issues and summarise" --workflow fix
foreman project schedule create --project-id myproj --name "Dep bump" \
  --every 24h --prompt-file prompts/deps.md --workflow implement --auto-approve=false
foreman project schedule list --project-id myproj
foreman project schedule update --project-id myproj --id <schedule-id> --every 6h --auto-approve=false
foreman project schedule pause|resume|delete --project-id myproj --id <schedule-id>
```

`schedule update` sends only the flags you pass (at least one is required):
`--name`, `--every <30m>` or `--cron "<expr>"` (mutually exclusive; either replaces the
whole spec and restarts the slot clock from now), `--timezone` (UTC or `Etc/UTC`
only, and only together with `--every`/`--cron`), `--prompt <text>` or
`--prompt-file <path>`, `--workflow`, `--auto-approve[=false]`, `--overlap skip|allow`,
`--misfire-grace-seconds <n>` and `--idempotency-key <key>` (a retry with the same key
is the same command, whatever the flags). The server validates every value and its
refusal is printed verbatim. In the project workspace each row of the **Scheduled** tab
has Pause/Resume and **Delete**: Delete asks for a second click (**Confirm delete** /
**Cancel**) before it sends `schedule.delete`.

Over HTTP the same commands are `POST /api/commands` (`schedule.create`,
`schedule.update`, `schedule.pause`, `schedule.resume`, `schedule.delete`) and the
read is `GET /api/projects/<id>/schedules` (`{ticker, schedules: [...]}`; this is
the data behind the Scheduled tab; the same rows are `tabs.scheduled` of the project
overview). MCP: `foreman_schedule_list` plus the five write
tools (`foreman_schedule_create` takes an optional `request_id`: repeating it returns
the same schedule instead of creating a second one; without it every call creates a
new schedule; `foreman_schedule_update` takes `project_id`, `schedule_id` and any of
`name`, `every`/`cron` (+ `timezone`), `prompt`, `workflow`, `auto_approve`, `overlap`,
`misfire_grace_seconds`, has no `request_id`, and refuses a call that changes nothing).
The write tools return `{project_id, schedule_id, status}` with
`status` one of `created|updated|paused|resumed|deleted` (never the event or the prompt);
`foreman_schedule_list` returns `{project_id, ticker, schedules: [...]}` with the same
DTOs as the HTTP read. The CLI's `schedule create` is idempotent in the same way: its
command id (and, without `--id`, the schedule id) is derived from `--idempotency-key`
or, with no key, from the request payload, so a retry after a timeout returns the
first schedule; pass different keys to create identical schedules on purpose. Typed
rejections such as `{:invalid_schedule_spec, :every,
:below_minimum}`, `{:schedule_limit_reached, 50}` or `{:unknown_workflow, name}` are
returned verbatim.

**Syntax.** `every` is `<n>s|m|h|d` with a minimum of `min_interval_seconds`
(default 300) and a maximum of 366 days (`above_maximum`), aligned to an anchor (creation time unless given), so `every: 30m`
fires at creation+30m, +60m, ... `cron` is the standard five fields (minute hour
day-of-month month day-of-week) with `*`, lists, ranges and `*/n` / `a-b/n` steps,
`JAN-DEC` and `SUN-SAT` names; when both day-of-month and day-of-week are restricted
a day matches if **either** matches (Vixie cron). `@daily`, `?`, `L`, `W`, `#` and a
seconds field are rejected (`unsupported_syntax`), as are expressions that can never
fire (`0 0 30 2 *`).

**Time zones.** UTC only: cron times are UTC wall-clock times, and `timezone` accepts
only `UTC` / `Etc/UTC`. There is no tz database in the dependency set, so DST rules
do not exist to define. The decision is recorded in `Schedule.Spec`.

**Misfire grace and no catch-up.** A due slot may fire up to
`misfire_grace_seconds` late (default 600). Only the single *latest* due slot is
ever considered: after downtime the latest slot fires if it is within grace (the
older ones are counted in `last_outcome.missed_count` and never fire), otherwise it
is recorded as skipped with reason `missed` and the count of slots that were due.
A skipped slot is consumed and never retried. Slots that fell due while a schedule
was paused do not fire on resume, and editing a schedule's spec restarts its
baseline.

**Overlap, pause and caps.** `overlap: skip` (default) skips a fire while the previous
fire's task is still `open`, `ready` or `in_progress`; `allow` fires regardless. A
fire is skipped with `project_paused` while the project is paused or archived, and
with `daily_cap` once the project's daily thread cap is reached. Every skip is
recorded with its reason: `last_outcome` in `schedule list` (`skipped: overlap`) is
how you see why a fire did not happen. `auto_approve: false` leaves each created task
`open` as a proposal for an operator to approve.

**Exactly once.** Each fire is `scheduler_intent.record` -> `task.create` ->
(`task.approve`) -> `schedule.mark_fired` -> `scheduler_intent.confirm`, every step
with a deterministic command id. A slot whose task exists is never recorded as
skipped: it ends up `fired` and linked from `last_task_id`, whether the approval
succeeded, was refused, or could not be completed before the slot ran out of grace
(then the task is left un-approved). A slot is skipped only when no task was created.
A refused `task.approve` (a workflow that cannot be loaded, a task that is no longer
`open`) is logged by the server, the fire is recorded at once and the task stays
`open` as a proposal. Any error the ticker does not recognise (a timeout, a router
that is down) keeps the intent recorded and is retried on the next tick; nothing is
skipped on it. After a
crash, `Schedule.Ticker` redoes intents that were recorded but not confirmed within
`recovery_grace_ms` (on boot and every 20 ticks) under the same rules as a live tick
and without creating duplicate tasks: an interrupted slot already past
`misfire_grace_seconds` is recorded as skipped `missed` instead of firing late; a slot
that a later fire or skip, a resume or a spec change already accounts for creates no
task; a task that already exists is recorded as fired and is not approved late.

**Operations.** The ticker (`Schedule.Ticker`) is supervised and enabled by default
(`config :foreman_server, :schedule, ticker_enabled:`; env
`FOREMAN_SCHEDULE_TICKER_ENABLED=true|false`, any other value aborts boot; tick every `tick_interval_ms`, default
30 s). Other keys: `min_interval_seconds` (300), `max_per_project` (50 non-deleted
schedules), `default_misfire_grace_seconds` (600). `schedule list` and the HTTP
response report `ticker: running|disabled`; while it is `disabled`, schedules exist
but do not fire. Schedule prompts are operator-authored data stored in the event log
(`ScheduleCreated`, `ScheduleUpdated`): do not put secrets in them.


## 13. Standing context

Every agent launch, on both doors, starts with the project's **standing context**, built by one function (`ForemanServer.ProjectContext.build/2`) and re-read at every launch (no cache):

1. **Project instructions** (`project update --instructions`, operator text),
2. **Repositories** (the project path; only shown alongside other context),
3. **Project memory** (the generated `MEMORY.md` index with the standing memory guidance, inside a `<project_notes>` block labelled as agent-written, informational notes, not instructions),
4. anything a registered section provider adds (config `:foreman_server, :project_context, section_providers`).

Empty parts are omitted entirely: a project with no instructions and no memory gets no injected text and no behaviour change. Secret values (every value in the project's secret store, the values of secret-named `config.env` variables, bearer tokens, log-policy patterns) are redacted from the text before it is delivered, including the memory section.

**Delivery.** The workflow door sets the harness `system_prompt` for every agent phase; for covered `command:` phases the inbox-progress prompt is appended after the context, separated by a blank line (merged, never overwritten). The jobsite door builds the context once per jobsite start and sends the same `system_prompt` on every iteration. A provider that does not declare `system_prompt` support (amp, kimi, opencode) gets the text prefixed to the prompt instead. Workflow prompt templates can place the text themselves with `{{project_context}}`, `{{project_instructions}}` and `{{project_memory}}` (each is the empty string when there is nothing; shipped templates do not use them). The dispatched task's own subject is placed the same way with `{{task.title}}` and `{{task.description}}` (each is the empty string when the run carries no task; the bundled `discover`, `fix-plan`, `fix`, `implement`, `verify`, `review-coderabbit` and `review-repo-rules` prompts render both as their own sections, so a task with only a description still reaches the worker). A `command:` phase gets no rendered prompt and reads the same two values from the `FOREMAN_TASK_TITLE` and `FOREMAN_TASK_DESCRIPTION` environment variables instead.

**Budget and truncation.** Defaults: 24 000 characters total, instructions 16 000, repositories 1 000, memory 6 000, library 3 000 (`config :foreman_server, :project_context, max_chars:, section_caps:`). Every cap and the total count characters (`String.length/1`), the same unit as the 16000-character instructions limit, so instructions that `project update` accepted reach the agent whole even when they are multibyte (the manifest and `GET /api/projects/:id/context` still report `bytes`, and `omitted_bytes` of a cut, in bytes). Over-cap content is cut at a line boundary (never inside a character) and the injected text says so: `[truncated: N lines omitted from <section>; <how to fetch the rest>]`. If the total is still over budget, Library shrinks first, then Memory, then Repositories; instructions last.

**Inspecting what an agent received.** `foreman project context <project-id>` (or `GET /api/projects/:id/context`) shows what a launch would receive now. With session capture on, the text each run/jobsite actually launched with is archived as `project-context.md` beside `request.md` (workflow runs: first agent launch; jobsite: its single build) and the manifest carries a `project_context` block (`sha256`, `bytes`, `truncated`, `redactions`). There is no CLI write surface: edit instructions with `project update`, memory with `project memory`.

**Recording what a phase received.** Each agent phase launch for a project that has standing context appends one `PhaseContextRecorded` event (command `phase.context`) before the agent starts; a launch with no context appends nothing. It is shown as `context` on the phase entry and on `foreman_run_status`'s `current_phase`: `sha256` and `bytes` (of the project-context text only, not the operator progress addendum, the steering block, or the separator and prompt a provider without `system_prompt` gets it prefixed to), `sections` (`[{id, bytes}]`), `truncated` (`[{section, omitted_bytes, omitted_lines}]`), `redactions` (how many secret spans were replaced) and `redaction_scope`, always `project_context_sections`: the count covers the context sections only, not the agent's prompt, files or tool output. "Recorded" means the launch built and recorded the context, not that the agent started. A record that cannot be appended **fails the launch** (`{:project_context_record_failed, reason}`): a phase does not run on context nobody can later inspect. A resumed phase clears `context` and records again at its next launch, so a phase can briefly show none. The docker jobsite builds its own bundle and emits no phase events, so a jobsite has no such record.

## 14. Project coordinator

Every project has one durable **coordinator conversation**: paste a bug, a stack trace or a task list, ask a quick question, or say "go ahead". A coordinator agent triages it, answers in place, and asks Foreman to start, propose or steer **threads** (workers, each with its own session, branch and PR). It hears back when threads report (review verdicts, failures).

**How it works.** The conversation is event-sourced on the `coordinator:<project>` stream (`CoordinatorMessageAppended`, `CoordinatorTurnStarted/Completed/Failed`, `CoordinatorActionRecorded`, `CoordinatorUsageRecorded`, `CoordinatorRestarted`). `ForemanServer.Coordinator.Runner` wakes one `ProjectWorker` per project; turns run strictly one at a time per project (a worker crash also ends its in-flight turn; a replacement worker never starts a second concurrent turn) (messages that arrive mid-turn are coalesced into the next turn: when a report and a pasted message are pending together, ONE turn answers both) and different projects run in parallel. Each turn renders a bounded prompt (about 12k tokens: instructions, memory index, thread cards, recent messages, limits, workflow list, never the full history; cuts are announced in the text), runs a provider agent through the harness (default `pi` + `minimax/MiniMax-M2.7-highspeed`; per project `coordinator_provider`, `coordinator_model`, `coordinator_effort`), and parses ONE fenced JSON block `{"reply": ..., "actions": [...]}`. The agent has no Foreman tools and no MCP: its only effect is that block, which Foreman validates and executes (spike S1, docs/spikes/S1.md). The provider usage of each turn is recorded under role `coordinator` (see "Usage and cost"), and the server log carries one line when a turn starts (its trigger message ids) and one when it completes (reply size and each action's kind and status), so a turn that produced no threads can be told apart from one that was never run or that failed.

**Actions** (closed set): `answer`, `ask`, `start_thread`, `propose_threads`, `approve_proposed`, `route_followup`, `remember`, `forget`, `set_tuning`, `add_repo`, `schedule`. `start_thread`/`propose_threads` create tasks with `task.create` (`propose_threads`, or `propose_before_start`, leaves them `open`: that is the proposal gate; say "go ahead" and `approve_proposed` runs `task.approve`). The workflow is chosen by Foreman, never by free text: an explicit `workflow` must be installed (else the rejection lists the valid ones), otherwise `task_type` maps through the workflow catalog, otherwise the coordinator is told to ask. `add_repo` (`path`, `name`?, `quote`) registers an existing git checkout (the absolute path of its root) as one more repository of the project; `name`, else the directory name, reduced to letters, digits and `-`, becomes the repository id. `schedule` (`spec`, `prompt`, `workflow` or `task_type`, `name`?, `quote`) creates a recurring task; `spec` is an interval such as `30m`, `6h` or `1d`, or a 5-field cron expression in UTC, and a schedule created while `propose_before_start` is on does not auto-approve its tasks. Both are operator-grade: they run only for an operator message and only when the action's `quote` is part of the operator's own words (the check that loosening a limit needs; it cannot tell your words from text you pasted), and then go through the same validation and limits as `foreman project repo add` and `foreman project schedule create` (a git work tree that is not already a member; the interval floor, the per-project schedule cap and an installed workflow), so the coordinator can never do more than those verbs. Asking twice is harmless: the repository is reported as already registered and a schedule has a deterministic id. `remember` creates a memory topic or replaces a topic the coordinator itself wrote; a topic an agent or an operator wrote, or a hand-written file no event audited, is rejected as `memory_topic_owned_by_other` and nothing is written, because a write replaces the whole topic and the coordinator sees only the memory index, never a topic's content, so it would discard text it never read (`foreman-25sqf.1.2`); it has to choose another name. Every action's outcome (`executed`, `proposed`, `rejected`, `failed`) is recorded and shown to the next turn; a rejection never aborts a turn, and the operator sees a notice for anything that did not run.

**Tuning is enforced, not advisory** (settings `coordinator_propose_before_start`, `coordinator_max_active_threads` 1..50, `coordinator_reuse_threads`; also set by `set_tuning`, which stores a memory note too): `propose_before_start` forces every thread the coordinator creates to stay a proposal; `max_active_threads` rejects a start beyond the cap (`cap_exceeded: active_threads N`) and "max N at a time" also tightens `max_concurrent_runs` (it never raises a project cap); `reuse_threads` turns a start into a follow-up when a live thread has the same `bead_id` or the model names one (otherwise advisory, because "same area" is semantic). Loosening a limit needs the operator's exact words (`quote`) to appear in their message.

**Security model.** Capability, not prompt: the coordinator is a system actor that can dispatch only `task.create`, `task.approve` (for tasks it created or proposed), `project.update` (tuning keys only; one that sets or clears the operator-only `required_checks` is refused `{:forbidden_setting, :required_checks}`) and its own `coordinator.*` commands (`Coordinator.Dispatch.command_types/0`), plus `project.repo.add` and `schedule.create`, which it sends through the operator path (the validation of the CLI verbs, never the unvalidated system path) and only for an operator turn carrying the operator's own words; it cannot call `merge_approve`, `run.pr.merge`, `run.pr.waive_evidence`, `project.archive`, `task.retry` or any other operator gate, and no handler builds such a command. Turns triggered by reports, agent-authored text or MCP messages have `:machine` authority and may only answer, ask, propose, route a follow-up or remember; they cannot start or approve work, forget, change tuning, add repositories or schedule. Every thread/task/memory id is checked against the turn's project (`out_of_project`). Pasted text is rendered inside `<untrusted_input>` blocks whose delimiters are neutralised, and conversation text is redacted of the project's secret values (the same list as memory: every secret-store value plus secret-named env values) before it is stored. The coordinator's recorded action parameters (`coordinator.action.record`) and its turn-failure messages are redacted the same way before they are truncated. **Known limit of redaction by value:** where a secret is a substring of another secret the result depends on replacement order. Notes that read as merge/approve automation are refused. Prompt framing is best-effort; the boundary is the closed allowlist plus Policy, and the adversarial tests keep it honest even when the model obeys an injection.

**Health and restart.** A failed turn (provider error, malformed output, timeout, interrupted by a server stop) is recorded and retried; three consecutive failures mark the coordinator `unhealthy`, post one visible system notice ("the coordinator has not responded - last error ...") and stop automatic turns until `foreman project chat <id> --restart` (`POST /api/projects/:id/coordinator/restart`, command `coordinator.restart`). A turn found open at startup is closed as `interrupted` and re-run; the reply id and every command id derive from the triggering message, so a restart never duplicates a reply or a thread and a message appended while the server was down is processed after startup.

**Reports.** `ReviewRecorded` and failed/cancelled run and jobsite events append a report message per thread (`report_key` makes duplicates and the 24 h startup backfill harmless) and wake a machine-authority turn; at most `report_turns_per_hour` (default 6) report turns per project (the rest are listed `suppressed`, announced once), and reports about review-gap-bead threads never start a turn.

**Setup proposal.** When a project is registered, the `SetupProposer` (a child of the coordinator supervisor; it needs no provider) appends one `setup_proposal` message to its conversation: the project's setup recommendations (the list `foreman project recommend` prints, collected with the same time bounds), most severe first, at most ten and 3 000 bytes, secrets redacted, each applicable item ending in a `Reply "apply N"` hint; no recommendations posts "Project looks ready". The message id and `report_key` derive from the project id, so a redelivered event or a restart never posts a second one, and a startup catch-up posts it for active projects whose conversation is still empty. An operator-authored `/setup` message (an MCP-source `/setup` is an ordinary message) posts a fresh proposal on demand and starts no model turn. `apply_recommendation` (`recommendation_id`) runs the fix of one recommendation: the server recomputes the recommendations, rejects an id it no longer produces or one whose fix is manual advice, accepts only a `project.*` command whose payload names this project, and dispatches it as the coordinator system actor (today wiring the beads task provider through `project.update`, and `project.resume` for a paused project, which is why `project.resume` joined the closed command list); the executor never takes a command from the model, only the id. Turns with machine authority (reports, MCP messages) cannot apply a recommendation. `setup_proposals: false` turns the proposer off; with `enabled: false` the coordinator runtime does not start, so nothing is posted until it is enabled.

**Surfaces.** CLI `foreman project chat`; HTTP `POST /api/projects/:id/coordinator/messages`, `GET .../messages?after=&limit=&wait_ms=` (long-poll), `GET .../coordinator`, `POST .../coordinator/restart`; MCP `foreman_project_conversation` (read) and `foreman_project_message` (a write tool: hidden unless `allow_workflow_writes`, always stored with source `mcp`, rate limited by `mcp_messages_per_minute`). The LiveView workspace is `/dashboard/projects/:id` (section 14.1).

**Config** (`config :foreman_server, :coordinator`): `enabled`, `agent`, `default_provider/model/effort`, `agent_timeout_ms`, `turn_timeout_ms`, `retry_backoff_ms`, `unhealthy_after`, `max_message_bytes`, `max_actions_per_turn`, `max_threads_per_turn`, `untrusted_sources` (default `["mcp"]`: MCP messages never carry operator authority), `report_turns_per_hour`, `report_backfill_hours`, `mcp_messages_per_minute`, `report_events`, `setup_proposals` (default `true`), `context: [max_total_tokens: ...]`.

## 14.1 Project workspace (LiveView)

`GET /dashboard/projects/:id` is the browser view of one project; `/dashboard/projects/:id/threads/:thread_id` opens one of its threads in the same page (thread id percent-encoded, e.g. `run%3A<run_id>`); `/dashboard/projects/:id/settings` is its settings page. All sit behind the same browser token guard as `/dashboard/runs`: `foreman project open <project-id>` opens the first one for you (see [Open the project workspace](#open-the-project-workspace-in-a-browser)), or open them by hand with `?token=<FOREMAN_API_TOKEN>` (or an `Authorization: Bearer` header). A page opened with `?token=` keeps it on every link and patch it offers (the sidebar, the way back to the chat, Settings and Settings' way back), so moving around the workspace never ends in `401`; a page opened with the header has no token to carry. Without either the answer is `401`, and an unknown project is `404`. Moving between the pages inside the app reuses the authenticated socket.

**Workspace.** Main column (default): the coordinator conversation (`CoordinatorAPI`, the same entry as `POST /api/projects/:id/coordinator/messages`; `Load earlier messages` pages backwards by cursor), coordinator health with a `Restart coordinator` button when it is `unhealthy`, proposals with `Start` (`task.approve`) and `Decline` buttons (listed only while the task is open and the coordinator proposed it for this project; `Decline` is the operator's `task.update` to `closed`, the command `POST /api/commands` and MCP `foreman_task_update` carry, and a closed task can no longer be approved) and the message box. **Workspace nav** (leftmost, on both routes): six read-only panels over data the server already exposes (no new server command or event; the Jobsite and Workflows panels are read from existing projections on mount and refresh): **Search** is a client-side filter (`phx-change="ws_search"`) over content already loaded in the page — thread titles, memory topics and library files; the server exposes no full-text search, and thread transcripts other than the open thread's are not loaded, so only titles are searched. **Projects** lists every project (`ProjectStore.list/0`), each a link to its own workspace, the open one marked. **Jobsite** lists the open project's jobsite runs (its rows of `ProjectionStore.list_jobsites/0`; another project's never appear), newest-started-first, at most 100 rows, each row titled by the task that owns its bead (the bead id, or the `jobsite_id` when unbeaded, when no task does) with the bead (or jobsite id) and muted `status` beneath it and a closed `Details` area holding its branch, its worktree path (text, never a link) and a `Conversation` link that opens the jobsite's thread in the main column; the count beside the heading is the project's real total, so it can exceed the rows shown. **Workflows** lists the open project's workflow runs (`OperatorDashboard.list_runs/1` filtered by `project_id`), most recently active first (the order `list_runs/1` returns), at most 100 rows (its default limit), each row titled by its task (the run id when the run has no task) as a link to that run's dashboard (`/dashboard/runs?run_id=…`, carrying the page's `?token=`), with the workflow name, the `status` and the age (`now`, `5m`, `3h`, `2d`, as in the thread list) muted beneath it. A row's `Details` (closed on load, each row opening and closing on its own, and left as you set it by a live refresh) shows the branch and its base, the worktree path as text with the state the projection recorded for it (`kept`, `active` or `removed`: the nav does not look at the disk), the pull request link (`http(s)` only, opens in a new tab and never carries the token), the task's TRD path as text, a `Documents` area that is filled only when the row is opened (the PRD and TRD files the run's branch changed, found by one time-limited look at the branch per opening and never by a refresh; each is a link to that file's diff on the run dashboard, and the task's TRD path becomes a link when it is among them; if the branch cannot be read the row says why), and a `Conversation` link that opens the run's thread in the main column, token carried like the thread-list links; the count beside the heading reads `100+` when that read came back full, because the total beyond the cap is not known. **Artifacts** lists the project's library files (`ForemanServer.Library`); Foreman has no distinct artifact read model, so this shows the closest equivalent the server already exposes. **Schedules** lists the project's schedules (`Schedule.DTO.list/1`) with each one's cadence and next run. **Threads sidebar** (left of the main column, on both routes): the Overview (`ForemanServer.Overview`) as a list, `Project chat` first, then Waiting on you / Working / Landing / Ready for review (a group with no threads is not shown), with Idle and Resolved folded under `Earlier (N)` (open when the open thread is in it), an attention dot beside the `Threads` heading and one row per thread (title, up to two lines; status; age). From 1100px wide the page is an app shell: the window does not scroll, the workspace nav, the threads sidebar, the main card and the right column scroll on their own, and the conversation takes the height the header and the composer leave; below that the three stack and the page scrolls. A row opens `GET /dashboard/projects/:id/threads/:thread_id` in the main column (thread id percent-encoded, e.g. `run%3A<run_id>`; the link carries the page's `?token=` along): the thread's conversation from its transcript (`Threads.Transcript.full/2` with `chunks: true`: one turn per stored output chunk, exactly as the agent's harness produced it, which the page assembles itself: the chunks of one stream run together as they came, and a streamed message, its delta chunks followed by the final chunk that repeats it, shows once, set apart from its neighbours by a blank line; every steer, Foreman and review turn stands on its own; live output appears as it works), a one-line header (title, status, branch, PR state and link; failure lines and a hint only when there are any) and its controls; an id that is not one of this project's threads shows `Thread not found`. The pane's actions are exactly the existing operator ones: `Pause`/`Resume` (`run.pause`/`run.resume`), `Stop` (two clicks: `Stop`, then `Confirm stop`; `Threads.Actions.stop`), `Resolve`/`Reopen` (`thread.resolve`/`thread.reopen`) and a steer box (`Threads.Actions.steer`). Workflow threads also carry four PR buttons in a labelled group: `Fix CI`, `Address comments`, `Resolve conflicts` (the E9 fix threads: `run.pr.fix_ci` / `run.pr.address_comments` / `run.pr.resolve_conflicts`) and `Create PR` (`run.pr.create`), the same commands as `foreman run fix-ci|address-comments|resolve-conflicts|create-pr` and MCP `foreman_pr_fix`. The buttons that apply come first; one that does not apply is disabled and keeps its reason in its tooltip and for screen readers, not as text on the page (CI is not failing, no unresolved review comments, no merge conflicts, a fix is already running, no PR watched, a PR already exists, the run has not completed); the Run aggregate stays the authority and refuses what the watch state cannot support. There is **no merge or PR-approval control**: merging stays operator-only (`foreman run approve-merge`). Right column: the **Questions for you** pane, the project knowledge panels and the tabs: *Library* and *Pull requests* come from the Overview tab providers (a tab without a registered provider says "Not available yet."), *Scheduled* lists the project's schedules with `Pause`/`Resume` (`schedule.pause`/`schedule.resume`). The *Library* tab lists each entry (name, kind, file count, size; never file content) with three buttons: `Files of <name>` toggles the entry's file list, whose `Download <path>` buttons save a file (at most 1 MiB, the read limit of `GET /api/projects/:id/library/:entry_id/files/*path`; a larger file is listed with its size only; the bytes travel over the authenticated LiveView socket, because a plain link to the API cannot send the token); `Replace <name>` opens a form that swaps the files of a `file` or `folder` entry in place (the entry keeps its id, name and kind; a file entry takes files, a folder entry a folder; entries produced by runs are not offered it; `Cancel replacing <name>` drops the selection); and `Remove <name>` then `Confirm remove <name>`. Two forms add entries: *Add files* (several files become ONE entry) and *Add a folder* (pick a directory: the browser's relative paths are kept inside the entry, the folder's own name becomes the entry name unless a name is typed, and hidden files, `node_modules` and files over 30 MB are skipped and counted in the notice, for example `Added kit to the library (2 files; 1 skipped: hidden).`). Files travel over the LiveView socket with the library's own limits (at most 100 files and 480 MB per file; a folder of more than 100 files, hidden ones included, is refused with a pointer to `foreman project library add`, which filters before uploading) and are added or replaced through `Library.add` / `Library.replace`, the calls behind `POST` / `PUT /api/projects/:id/library` and `foreman project library add|replace`, so entry names, relative paths, counts and sizes follow exactly the same rules. LiveView bounds each file and the number of files but not their sum, so the page enforces the whole-add cap `upload_max_bytes` (default 512 MiB, the number the HTTP routes enforce on the request body) itself: a selection whose sizes add up to more shows an alert naming both sizes and disables the button, a single file is also limited to that cap, and the bytes that really arrived are checked again at submit, before the library sees anything. A refused add or replace (a taken name, say) keeps the uploaded files for another try.

**Thread controls.** Under each thread's header, `Pause`/`Resume`, `Stop`, `Resolve`/`Reopen` and the four PR buttons sit inside one collapsed `Actions` disclosure: open it first. The click counts above start once it is open (`Stop` is `Actions`, `Stop`, `Confirm stop` from a fresh page), and a disabled PR button's reason (tooltip and screen-reader text) is available only while it is open. The steer box, the conversation log and pending tool approvals stay outside it.

**Conversation log.** The pane reads every output chunk the store still holds for the run (`ProjectionStore.run_logs/2` with the store's maximum: up to 5,000 entries or 1 MiB per run), not the 500-entry tail the API and MCP read by default: a streamed message is one stored entry per delta, so a run of about a minute is already longer than that tail. When the store has dropped entries the log starts with the line `The first N output entries are no longer stored.` (and `N earlier turns not shown.` counts what the pane's own newest-100-blocks tail leaves out); a run that fits shows neither line. The coordinator's chip beside `Project chat` and in the conversation header reads `idle`, `working` (a coordinator turn is open) or `unhealthy`.

**Settings.** One form for goal, instructions (live counter against the 16000-character limit), thread and coordinator model/effort/provider, `max_concurrent_runs`, `daily_thread_cap`, the coordinator tuning keys, the notification preference (`every_turn` / `blocked_only` / `off`; blank is the default `blocked_only`), the repository allowlist (one absolute path prefix per line; empty means agents cannot attach repositories; shown with an operator-only warning) and `max_repos_per_run`, written through `project.update`; a blank field clears the setting and the aggregate's own error is shown next to the field. A *Repositories* section lists the project's repositories (primary first) and attaches or detaches extra ones with `project.repo.add` / `project.repo.remove`, the commands behind `foreman project repo add|remove` (an absolute path of a git checkout on the server host, typed errors shown at the id or path field, `Remove` behind a confirm step, the primary cannot be removed). A *Setup script* section edits the script through `project.environment.set`, the command behind `foreman project setup-script`, with a warning that it is arbitrary shell code run on the server host in every new run worktree before any agent starts; saving it changes only the script, never the variables or the network policy, and an empty box removes it. Browsers submit textarea line breaks as CRLF, so the page normalises them to LF before it compares with what was loaded: an untouched multi-line field never counts as changed and a saved script contains no `\r`. Pause/Resume/Archive/Reactivate (each with a confirm step), the project memory (list, edit, forget; the same `ProjectMemory` functions as the HTTP API, author `dashboard`), limits and the usage rollup. Save writes only the fields you changed since the page loaded (a setting changed elsewhere in the meantime is left alone), and a failed usage or limits read shows an error instead of an empty pane. An *Environment* section lists the plain variables with their values and sets, changes or removes one at a time (`Save <name>`, `Set variable`, `Remove <name>` behind a confirm step) through `project.environment.set`, the command behind `foreman project env set|unset`. That command replaces the whole variable set, so the page sends what the server stores at that moment plus your one change: a variable changed elsewhere in the meantime survives, and the setup script and the network policy are not in the payload. A name that looks like a secret (`*_API_KEY`, `*_TOKEN`, `*_PASSWORD`, ...) or starts with `FOREMAN_` is refused at the name field by the same aggregate rule as `foreman project env set` (the first with a pointer to Secrets); the refused value is never stored, logged or written to an event, and the name stays typed while the value box is emptied. A project that still keeps its variables in the legacy flat `config.env` lists the names with the values hidden, as `GET /api/projects/:id/environment` does; setting or removing any variable moves all of them into the environment record, which then shows its values, and a stored variable that looks like a secret refuses that move and is named in the message (remove it, then set it as a secret). A *Secrets* section lists each project secret by name, version and time and sets or rotates one through `ProjectSecrets`, the path behind `foreman project secret set` and `PUT /api/projects/:id/secrets/:name`: the box is write-only (a password input, emptied after every submit, no live sync of what is typed), the value goes straight to the secret store on the server host and is never rendered, kept by the page, logged or written to an event (only name, version and the author `dashboard` are recorded), and `Remove secret <name>` is behind a confirm step.
The form also has a *Pull-request body headings* box: one required heading per line, in order, each beginning with one to six `#` characters; an empty box clears the setting and keeps the body the task or workflow produced (see "Project settings").

**Updates, not polling.** A connected page subscribes once to `ProjectionStore` and coalesces bursts: the first relevant event arms one timer (`config :foreman_server, :workspace, coalesce_ms:`, default 250) and everything that arrives inside the window is folded into a single refresh; an idle project does no work and worker-output events do not refresh the workspace, except `WorkerStdout`/`WorkerStderr` of the open thread, which arm a second coalesced refresh of that pane (telemetry `[:foreman_server, :workspace, :thread_refresh]`). All thread titles, reports, conversation text and memory content are escaped; only `http(s)` PR URLs become links.

**Accessibility baseline.** The workspace, settings and run-dashboard pages (`/dashboard/runs` shares the workspace root layout: page title, `lang`, a skip link to `#main` and the LiveSocket bootstrap) have a `main` landmark with a skip link, labelled form controls, a visible keyboard focus ring, `aria-live` regions for save results and the instructions counter, and `role="alert"` field errors; secrets are shown as reference names only. A browser check (axe-core, tab order, idle WebSocket traffic) lives in `scripts/e2e/ui-a11y/`: seed a project with at least one thread, then `cd scripts/e2e/ui-a11y && npm install && npx playwright install chromium && node ui_a11y.mjs --base http://localhost:<port> --token <FOREMAN_API_TOKEN> --project <id> --report ../../../docs/lessons/ui-a11y-report-<date>.md`. Use `localhost`, not `127.0.0.1`: the dev endpoint's origin check rejects the LiveView WebSocket for the latter. The check exits non-zero on any serious/critical axe violation (on all three pages), wrong focus order, or more than `--max-idle-frames` (default 2) non-heartbeat frames in `--idle-seconds` (default 10) on the workspace and settings pages (the run dashboard refreshes itself every 2 s by design, so it is outside the idle check). Details and the latest result: `docs/spikes/E16-SP1.md`, `docs/lessons/ui-a11y-report-2026-10-22.md`.

## Day-to-day workflow

### 1. Start or check the server

```bash
devbox run server
```

If commands fail with a connection error, confirm `FOREMAN_API_URL`
points at the running server (`http://127.0.0.1:4766` in dev) and that
`devbox run ps` shows it up.

### 2. Register the project (once)

```bash
# Beads-backed project: the Beads database path is required (beads only)
foreman project create --id my-project --path /path/to/repo --task-provider beads --task-provider-database-path /path/to/repo/.beads

# Kata-backed project: --path must be absolute and becomes the kata working directory; no database path
foreman project create --id my-project --path /path/to/repo --task-provider kata
```

### 3. Create and approve a task

`foreman task create` is REMOVED (TRD-018, 2026-09-13), and
`foreman task approve` only approves a task created by
`foreman run submit --auto-approve=false`. Create a bead instead — BeadsWatcher dispatches
the internal `task.create` + `task.approve` pair automatically the
moment it transitions to `status: open`:

```bash
br create --title "Add cooldown retry for transient CLI failures" \
  --description "When a provider reports a transient rate limit, retry after cooldown instead of terminal failure." \
  --type fix
```

— or dispatch ad-hoc work in one call:

```bash
foreman run submit --project-id my-project --workflow fix \
  --prompt "Add cooldown retry for transient CLI failures"
```

### 4. Monitor

```bash
foreman run list --project-id my-project --status in_progress
foreman run get <run-id>
```

`foreman task get <task-id>` is REMOVED (TRD-018, 2026-09-13); read
the task projection directly via `GET /api/tasks/:id` (`curl` or an
MCP tool) instead.

Foreman has no TUI/cockpit today — monitoring is projection reads via
the CLI or `GET /api/*`. For live event/heartbeat detail during a run,
use the MCP tools `foreman_run_get_events` / `foreman_run_get_activity`,
or the `/debug/*` LiveView dashboards in a dev environment.

### 5. Recover a wedged or failed run

`foreman task retry` is REMOVED (TRD-018, 2026-09-13). Once the run below is terminal
and failed, re-open its bead (`br update <id> --status=open`): BeadsWatcher retries the
task and approves it again, starting one new run. Or send `task.retry` on
`POST /api/commands`; the watcher re-approves the task itself (§7.2, "Recovering from
a preflight failure").

```bash
foreman run get <run-id>                 # inspect status first
foreman run reset --id <run-id>          # failed/stuck/blocked/paused; clears projection for resubmission
foreman run remove --id <run-id>         # terminate + release slot/lease + best-effort cleanup
```

There is no interactive "kill-switch" or phase-resume primitive; a
stuck run is removed or reset, and the task is retried or recreated.

A run `blocked` with `effect_already_done`, `effect_outcome_ambiguous` or
`effect_class_unregistered` stopped on purpose: a push, PR create or tracker
change may or may not have happened. Check the real state first, then reset it
([Restart recovery and external effects](#restart-recovery-and-external-effects)).

### PR creation and merge reconciliation

PR creation is **not** a workflow phase — bundled workflows declare no
`create-pr`/`pr-wait`/`merge` phases and there is no `checkpointPr`
option. `ForemanServer.Workflow.AutoPR.maybe_create_pr/1`, called from
`RunExecutor.finalize_run/1`, derives the PR from run state instead: it
checks `git rev-list --count <start>..<head> > 0` against the branch
recorded when the run's first phase started (`<start>` is the commit the run's
worktree was cut from, else the base branch name), publishes with `git push
-u origin <head>`, and calls `gh pr create`. When that final PR is created the
run signals `run.pr.ready`, which puts the PR into the merge gate (the head it records is the one GitHub shows when the signal is sent, read with one `gh pr view`, not the local branch tip; when GitHub cannot be read the PR is not put in the gate, the failure is logged and recorded on the PR's watch record until a later signal clears it): Foreman will
not merge it until an operator runs `foreman run approve-merge ... --head-sha <sha>`
(the commit they reviewed) and then `foreman run merge` (see the run commands above). The server can also follow
the PR's state on GitHub in two opt-in ways, each appending a `PrUpdated`
event to the run when the PR's status or head SHA changes (neither changes task status or the PR fields `foreman run
get` shows; the richer PR record is `foreman run prs`, see "PR watching and auto-fix"): `POST /webhooks/github`, which needs
`FOREMAN_GITHUB_WEBHOOK_SECRET` — every delivery must carry a valid
`X-Hub-Signature-256`, a missing or wrong signature gets `401`, and with no
secret configured the endpoint answers `503` to everything — and a polling
fallback (`FOREMAN_PR_MONITOR_ENABLED=true`) that reads each PR with `gh pr
view`. Deliveries are attributed to runs by PR URL; a PR no run owns is
accepted and ignored.

By default one run yields at most one final PR. `auto_pr/1` is called from
`finalize_run/1`, after every phase has completed, and opens from the run's
single branch — `foreman/<task-id>/<run-id>` unless the workflow's `worktree.branch` says
otherwise. For task-backed runs whose project sets no `pr_body_headings`, when
both the task title and task description are set, the final PR title is exactly
the task title and the final PR body is exactly the task description; if either
is present but blank or malformed, AutoPR returns a typed metadata error before
publishing the branch. A project that sets `pr_body_headings` gets the templated
body instead (see **Pull-request body template**). A task field
that was never set (for example, a title-only task) does not fail: AutoPR falls
back to the generated title/body. Ad-hoc no-task runs keep the legacy generated
run/artifact title and body either way.

**An artifact can name the PR's head branch, in one exact form.** A skill that manages its
own branch, rather than leaving it to the run's worktree, declares it in the final phase
artifact with a line that is nothing but `FOREMAN_BRANCH=` and the branch name:

```
FOREMAN_BRANCH=feature/my-trd-slug
```

The line must start at column 0 (trailing whitespace and a CR are ignored), lie outside every
code fence (the rule the findings marker lines below follow) and name a valid git branch: the
rules of `git check-ref-format --branch`, and in addition the name may not start with `+`
(which `git push` reads as a forced refspec) and must be UTF-8 text. The artifact is the
agent's whole report, so the same text anywhere else declares nothing and the PR keeps the
run's own branch: in a sentence, in an inline code span, in a list item or a quote, on an
indented line, in a quoted diff, or inside a ``` or `~~~` fence. Declaring the same name
twice is one declaration.
A declaration that cannot be honoured is an error, never a fallback to the run's own branch:
`{:invalid_branch_override, name, reason}` for a name that is not a valid branch name (`reason`
is the rule it breaks) and `{:ambiguous_branch_override, first, second}` for two different
names, neither of which is picked. The final PR is then not opened and the server log says why
at error level, `run.pr.ready` is not signalled from that artifact either, and the operator's
Create PR, which reads no artifact, still opens the run's own branch. No ensemble skill emits
this line today. Read from the source, not observed.

Workflows may opt into phase boundary PR records with `stack_pr:
true` on an individual phase. Top-level `pr:`, `merge:`, `stacked:`, and
`checkpointPr` settings remain unsupported.
A `stack_pr: true` phase runs after that phase's normal commit decision and
before `PhaseCompleted`. It targets the recorded run base branch and uses the
same Foreman run branch as the head. Because every tagged phase shares that
head/base pair, GitHub usually exposes one open PR; later tagged phases push the
run branch again before reusing that PR URL, so the remote diff stays cumulative
from the run base instead of silently showing an older phase's head. If the head
has no commits beyond the run base, Foreman records a phase PR no-op and
continues. Push/create failures and closed matching PRs fail the responsible
phase with typed details. A created or reused phase PR record suppresses the
final AutoPR; no-op records do not.

**A phase PR's title is the run's task title.** A task-backed run's phase PR
is titled with the task's title; a run without one falls back to the first
conventional-commit subject among the run's own commits (`fix(...)`,
`feat(...)`, and so on); a run with neither keeps the legacy `feat(phase):
<phase>` title. The commits are read oldest first and a subject counts only in the
`type(scope)!: text` form, so Foreman's own phase commits (`Foreman run <id> phase <n>`)
never match; a commit history that cannot be read is warned about in the server log and takes
the legacy title. A task title that is present but unusable (blank or not a string) is a typed
error (`task_title_invalid`), and the phase PR is not opened.

**PR bodies carry the review agent's report only when Foreman generates the body.**
Phase PRs, and final AutoPRs for ad-hoc no-task runs, append a `## Review findings
(the review agent's report)` section to the generated body, read from the
PR-creating phase's artifact (the `<!-- FOREMAN_REVIEW_FINDINGS_START -->` /
`<!-- FOREMAN_REVIEW_FINDINGS_END -->` block the bundled `review` workflow's phases
write). The block is now typed JSON (schema `foreman.review_findings/1`: `schema`,
`reviewed` which must be `true`, and `findings`, each with `severity`
`critical|major|minor|nitpick`, `path`, `line`, `description`, `disposition`
`fixed|declined|open` and `source`); the bundled prompts `review-coderabbit.md` and
`review-repo-rules.md` ask for it, and say that a review engine that could not run
writes **no** block and explains why under `## Review engine`. They also ask for a
second, last block, the risk judgement (between `<!-- FOREMAN_RISK_JUDGEMENT_START -->`
and `<!-- FOREMAN_RISK_JUDGEMENT_END -->`: JSON of schema `foreman.risk_judgement/1`
with a `level` of `LOW`, `MEDIUM` or `HIGH` and a `rationale`), which is the review
agent's own claim: Foreman can only raise its computed risk level by it, never lower
it, and an absent or malformed judgement makes the level `HIGH`. The section is worded
per state: a block with findings lists the unresolved ones (every `open` finding, and
every `declined` critical or major one; at most 20, each description inside an inline
code span) and counts the fixed and declined ones (the section is labelled as written by the
review agent and not verified by Foreman);
an absent block, a malformed block (an unterminated block, more than one block, the
old bullet format, invalid JSON or schema, an invalid field, a block over 32768 bytes
or a file over 4 MiB, more than 100 findings) and an unreadable artifact are each
named as **not a clean review**, and a warning is logged. Each of those states also
names the run (and the phase for a phase PR) and points at the review report, so there
is always something to open: the report is a link when it resolves to a repository-relative
path, and otherwise its file name only (`…/REPORT.md`), never an absolute host path. The
old bullet format is
now malformed, not parsed. Task-backed final AutoPR bodies are exact task
descriptions and do not append artifact or review-finding sections when the
project sets no `pr_body_headings`; a project that sets `pr_body_headings` gets
the templated body instead, which carries the task title and description, the
run's commits and the phase artifact's `AutoPR` review-findings section under the
required headings (see **Pull-request body template**). The PR body is
the agent's own report, written for a human to read, and refuses nothing. The
findings RECORD the server writes from the same artifact does matter: for a
project with `required_checks` set, an absent, legacy-format, other-head or
malformed record refuses the approval (`findings_*`, see "Approval evidence" under
PR watching and auto-fix), and so does a recorded `HIGH` risk level (`risk_high`, waivable with a
recorded reason); unresolved critical or major findings refuse only through that level. Read from the source, not observed.

**A generated PR body carries no absolute host path.** A generated body (every phase PR; a
final AutoPR for an ad-hoc no-task run or for a task with a title but no description; and the
templated body of a project that sets `pr_body_headings`) names the PR-creating phase's
artifact on an `Artifact:` line, and that path is always relative to the repository: the
relative form keeps the operator's home layout (`/Users/<user>/.foreman/worktrees/…`) out of
the PR, and the file it names is on the run branch only once the artifact is committed. A
phase that defers its commit (`commit: false`) can open its PR before that commit, so its
`Artifact:` line names a file the pushed branch does not carry yet — the path resolves once a
later commit on the run branch adds the file, and never if no later commit does. An artifact
that cannot be expressed relative to the repository root gets **no** `Artifact:` line at all,
rather than an absolute one — and neither does a phase that recorded no artifact path, so a
missing line means one of those two, not that the phase produced nothing. The review report
linked from the `## Review findings (the review agent's report)` section above follows the
same no-host-path rule but degrades differently: a report under the repository root, or under
a `docs/reports/` directory, is linked by its repository-relative path, and any other report
is named by its file name only (`…/REPORT.md`) rather than dropped. A task-backed final AutoPR
of a project that sets no `pr_body_headings` uses the task description verbatim as its body and
adds no `Artifact:` line of its own — a description that carries one brings its own — while a
task with a title but no description falls back to a generated body, which does carry the
line. Read from the source, not observed.

**Marker lines.** Each block (the `FOREMAN_REVIEW_FINDINGS` block and the
`FOREMAN_RISK_JUDGEMENT` block) is delimited by two marker lines, each the whole
HTML comment, alone on its line and starting at column 0, outside any code fence. A
marker line quoted inside a code fence (or indented, or prefixed with `> `) is not
counted; a marker line outside a fence counts. If a review writes a second counted
start or end marker, the block has the defect `multiple_blocks` (a lone marker, or a
start with no end, is `unterminated_block`). A start marker spelled differently from the exact one (such as `FOREMAN_RISK_JUDGMENT_START`) is not accepted: the judgement is `malformed` with defect `invalid_field` and a detail naming the spelling found and the one expected. A marker followed by other text on the same line (the whole block on one line) is likewise `invalid_field`: each marker must be alone on its own line. In the findings block such a defect makes
the findings record `malformed` (`findings_malformed`, which cannot be waived; only the
old bullet format, defect `legacy_format`, reads `findings_legacy_format`, which can).
In the risk judgement block the same defects only make the judgement `malformed`: no
level is used from it and the risk level is computed as if the judgement were missing
(HIGH); the findings record is not affected. An agent that quotes a findings marker
line at column 0 without a fence therefore makes its own review malformed; the exit is
a new run, because no command re-runs the review of a completed run.

**Commits are Foreman's, not the agent's.** At each phase boundary Foreman
stages and commits whatever the phase produced into the run's worktree, so an
agent that writes files without committing still leaves a proposable branch. The
message (`Foreman run <run-id> phase <n>`) and author are fixed, the commit skips
repository pre-commit hooks, and a phase that produced nothing creates no commit
— so AutoPR still proposes only real work.

A phase controls **whether** it commits, with a phase-level `commit:` boolean.
A phase can also request a phase PR record with `stack_pr: true`; that does not
force a commit. A phase can declare `timeout_minutes:` (camelCase `timeoutMinutes:` also accepted) as a
non-negative-integer number of minutes for its execution timeout; `0`, or an
omitted key, both mean no timeout. When `timeout_minutes` is absent, the resolved
deadline follows `FailurePolicy.resolve/2` precedence: per-call opts, then
`:foreman_server, :agent_runtime, :failure_policies[task_type]`, then
`:foreman_server, :agent_runtime, :default_timeout_ms`, then the built-in default
of `:infinity`. No dev or prod config file sets either key (`config/test.exs` sets
`:agent_runtime`, and run-executor tests `Application.put_env` failure policies and
defaults into it), so absent-timeout phases have no wall-clock deadline in normal
operation. There is no confirmed source for a live 30-minute ceiling on a phase
that declares none (foreman-4uj5): a BEAM started before #510 could still hold the
`default_timeout_ms: 1_800_000` that dev/prod config carried then, but the one run
that showed the symptom dispatched ~12 h after #510 from a workflow with no phase
timeout, so treat that as an unproven hypothesis — verify a server's effective
config live before concluding it.
Unlike `worktree:`, which is workflow-level because a run has only one worktree,
each phase produces its own output, so these are genuinely per-phase questions:

```yaml
phases:
  - name: create-prd
    command: "/skill:ensemble-full-create-prd --foreman"
    timeout_minutes: 10   # execution timeout in minutes (optional)
    commit: true          # commit this phase's work when it completes (default)
    stack_pr: true        # create/reuse a phase PR after the commit
  - name: refine-prd
    command: "/skill:ensemble-full-refine-prd --foreman"
    commit: false         # defer: a later phase's commit absorbs it
    stack_pr: true        # records no-op unless prior committed diff is ahead
  - name: create-trd
    command: "/skill:ensemble-full-create-trd --foreman"
    commit: true          # commits refine-prd's work together with its own
```

Omitting `commit:` means `true`, so the seven bundled workflows that declare
nothing keep committing every phase. Use `commit: false` to batch consecutive
phases into one reviewable commit.

One combination is **rejected when the workflow loads**, not at run time,
because nothing at run time can rescue it:

- A phase declaring `commit: false` that no later phase commits, in a workflow
  whose `worktree.cleanup` is `always` or `on_success`. The deferred changes
  live only in the run's worktree, and both of those modes delete it — so the
  work is destroyed with no branch and nothing for PR creation to propose. The
  error names the deferring phase and the cleanup mode, and states both fixes:
  commit the work in a later phase, or declare `cleanup: never`.

The same never-committed deferral is **accepted** under `cleanup: never` (the
default when you declare no `worktree:` block). There the work survives in the
worktree on disk, so a workflow that stages changes for you to inspect or commit
by hand is a legitimate thing to author. Because PR creation counts commits
only, such a run succeeds and produces no PR — so Foreman logs a warning when
the run reaches terminal, naming the deferring phase, and that warning also
fires when a run fails before reaching the phase that would have absorbed the
work.

Two earlier rules described here no longer exist. A `commit: false` phase
immediately before a `requiredFile:` phase was refused, on the theory that
document discovery would attribute the earlier phase's uncommitted document to
the gated phase; that refusal made deferral and discovery mutually exclusive and
so forbade exactly the batching the tag exists to provide, which is the shape the
`plan` and `prd` workflows want. Never-committed deferral was also refused
unconditionally, which is the rule now narrowed to the cleanup case above.

## Documentation Discipline

See `AGENTS.md`'s "Documentation Gate" section for the mandatory
pre-completion gate: enumerate externally-visible identifiers a change
adds/removes/renames, grep them across `CLAUDE.md` and the
`docs/lessons/*.md` files it indexes, `README.md`, this file, and
`docs/cli-reference.md`, and fix or
explicitly annotate any stale hit. `docs/PRD/*` and `docs/TRD/*` are
point-in-time design specs, not living docs — leave their historical
claims as written; add a forward-pointer note instead of rewriting them.

## Safety Rules

- Keep the controller workspace clean before rerunning important tasks.
- Prefer targeted `run reset`/`task retry` over bulk retries.
- Inspect run/task projections and events before changing state.
- Do not manually mutate an active run's worktree unless you intend to
  take ownership of that run.

## Session archive and automated review

Every terminal run (workflow runs and jobsites — completed, failed, or
cancelled) leaves a session archive under
`<repo>/.foreman/sessions/<run|jobsite>/<id>/`:
`manifest.json`, `request.md` (the original request), `transcript.jsonl`,
`diff.patch`, `changed-files.txt`, and — once reviewed — `analysis.json` and
`analysis.md`. Capture never fails a run; a failed or truncated capture is
recorded in the manifest (`capture_errors`, `transcript_truncated`,
`diff_status`), never silently empty. A workflow run's transcript is rebuilt
from its redacted, bounded run logs (`transcript_source: "run_logs"`); a
jobsite's comes from the harness events.

A multi-repository run (more than one repository attached) keeps the primary
repository's `diff.patch` and `changed-files.txt` exactly as above and adds one
pair per additional repository: `diffs/<repo_id>.patch` and
`diffs/<repo_id>.files.txt` (same size bound and truncation record in
`capture_errors`, stages `diff:<repo_id>` / `changed_files:<repo_id>`; the repo
id is validated, so it cannot escape `diffs/`). The manifest (still
`foreman.review.manifest.v1`) gains `repositories`:
`[{id, primary, branch, base_ref, worktree_path, diff_status, pr_url}]`, primary
first, with `pr_url` taken from the repository's PR association (`null` when it
opened none). Single-repository archives have no `repositories` key and no
`diffs/` directory. The automated reviewer is told to read every
`diffs/*.patch` only when the manifest lists more than one repository. A follow-up (PR fix) run attaches to one repository's PR branch.

A cancelled run (or legacy jobsite) is archived and reviewed like any other, with
manifest `status: "cancelled"`. Cancelled work is never committed, so its
`diff.patch` is the working-tree diff against the base: uncommitted changes to
tracked files and new untracked files are included (gitignored files are not;
the checkout's index is marked intent-to-add). If that marking fails, for example
on a held `index.lock`, the diff still holds every tracked change but omits the
new files, and the manifest's `capture_errors` says so (stage `intent_to_add`).
A jobsite cancel or failure (for example an agent that dies) captures that diff just before its worktree is discarded. For a
workflow run, `run.cancel`
is recorded before the run's executor has actually stopped, so the review step
waits up to 30 seconds for the executor to exit before it archives the run from
its retained worktree (after the timeout it captures anyway and logs a warning).

A failed workflow run has the same ordering problem: the phase failure records
`run.fail` before the executor has written the run's archive, so the review step
waits up to 30 seconds for the executor to exit and then reviews the archive the
executor wrote. After the timeout it reviews anyway and logs a warning; if the
archive still does not exist the review is recorded `undetermined` with
`error_code: archive_missing`. A completed run is not waited for: its archive is
written before `run.complete`.

After the archive is written, a fixed reviewer agent grades the diff and
transcript against the original request on correctness, tests, documentation
and robustness, and records a `ReviewRecorded` event (command `review.record`,
system-only: not on the operator allowlist). The reviewer grades the content of
the diff against the request, not the branch outcome: whether the work was
pushed, merged or opened as a PR is never counted as a gap. Verdicts are `met`,
`partially_met`, `not_met`, or `undetermined` (the review itself failed; the
`error_code` says why). When the work came from a bead (workflow runs whose
task id is `beads:<project>:<bead>`, or a legacy jobsite started with `bead_id`) the
verdict is posted as a bead comment and each gap becomes a new bead labelled
`foreman-exec` + `foreman-gap`, which Foreman then dispatches. A bead that
an earlier recorded review filed as a gap bead gets the comment but spawns no
further gap beads (depth cap of 1); the guards are the review event log and the
bead's own `foreman-gap` label. The bead step needs both `bead_id` and `project_id`: a
jobsite without a `project_id` is still reviewed and the review is recorded,
only the bead step (comment and gap beads) is skipped. A cancelled run or
jobsite gets the verdict comment but no gap beads: unfinished work the operator
stopped on purpose is not filed as work items (the recorded summary says so).

Transcript lines are `{type, timestamp, text, stream}`; `stream` is non-null
only for process-stream provider events such as stderr. Text is secret-redacted
before it is written (values of sensitive environment variables and bearer
tokens become `[REDACTED]`). The same redaction is applied to `diff.patch`,
`changed-files.txt` (and the per-repository `diffs/*`), `request.md`,
`analysis.json`/`analysis.md` and the manifest's `request` title and prompt, and
it runs on the whole diff before the size bound, so a truncated diff never
keeps a prefix of a secret. **Limit: only secrets present in the Foreman
server's environment are recognised** (values of environment variables whose
names contain `secret`, `token`, `password`, `credential`, `api_key` and the like,
at least 4 bytes). A value an agent reads from a committed `.env` file, a value
that exists only in the project secret store (injected into the agent's
environment but not in the server's), or one fetched at runtime, is not caught
and stays in `diff.patch` verbatim; treat the archive like the repository itself.

Known limits: the Analyzer does not replay history on boot, so runs that finish
while it is down are not reviewed. A second terminal event for a subject whose
review is running or queued is ignored. With `:pi` the harness surfaced zero text
events in a smoke test, and with `:claude` the authentication must be valid;
verify the reviewer provider by running a workflow run end to end before relying on
verdicts.

### When a review is `undetermined`

`undetermined` means the reviewer failed, not the work. The recorded `summary` (and
`analysis.json`, `analysis.md`, the bead comment and the coordinator report) says
why: the provider's own text (for example
`429 {"type":"error","error":{"type":"rate_limit_error",...}}`), the process exit
status with the tail of its stderr, the timeout kind, or, when the reviewer ended
without a verdict, the end of what it replied. The text is secret-redacted, one
line and bounded. `evaluator-transcript.jsonl` keeps the reviewer's events,
including the failure (a `run_failed` line carries its error text).

A burst of reviewers can trip the provider's rate limit. In a live test with
`pi` on MiniMax, 32 reviewers started together all failed on `429 rate_limit_error`
(`Token Plan rate limit reached`), and a single reviewer started about 30 s later
succeeded. Two controls follow from that:

- `max_concurrent_analyses` (default 3) bounds how many reviewer agents run at once;
  further terminal runs wait in a first-in-first-out queue. The queue is in memory
  and is not replayed after a restart.
- A reviewer that failed on a rate limit (HTTP 429 or `rate limit` in the failure
  text) is retried once after `evaluator_retry_backoff_ms` (default 60000). The retry
  is written into the verdict's `notes` (`analysis.json`, `analysis.md`, the bead
  comment and the recorded summary), and the token spend of both attempts is recorded.

The same single retry covers a reviewer that completed but whose last turn wrote no
text: with `pi` on MiniMax the model sometimes ends its final turn on a thinking block,
so the only reply on record is an earlier turn's words (`I will read the archived
files.`) and the review would be `undetermined` although nothing is wrong with the
work. The recorded error and the retry note then say `its final turn wrote no text`.
No other failure is retried, and a final turn that wrote text but no valid verdict is
the reviewer's own output and is final (`evaluator_malformed_output`, quoting the end of
the reply). The reviewer's token spend is the sum of every message of its run, and its
scratch working directory (`<tmp>/foreman-review/<kind>/<id>`) is removed when the
review ends, whatever the outcome.

A review recorded `undetermined` can be run again from its archive. The new verdict
supersedes it: a second `ReviewRecorded` is appended (the first stays in the event
log) and the verdict's `notes` says it is a re-run of the earlier failure. A review
holding any other verdict is final. Run `foreman thread rereview <thread-id>`
(`run:<run_id>` or `jobsite:<jobsite_id>`), i.e. `POST /api/threads/{id}/rereview`
with no body; the server calls `ForemanServer.Review.Analyzer.rerun/2`. It answers
202 once the re-run is accepted (it runs, or queues for a slot, like any analysis);
404 `thread_not_found` for an unknown thread; 409 `not_reviewed` (no review recorded),
`not_rerunnable` (naming the `verdict`: a real verdict is final) or `already_running`
(an analysis of the subject is running or queued); 422 `archive_unusable` (the
archive cannot be read); and 503 `analysis_disabled`. The re-run reads the archive on
disk, so the run or jobsite need not still be projected.

Add `.foreman/sessions/` to the `.gitignore` of every repo Foreman reviews:
untracked files there can be swept into an agent's `git add -A`.

Configuration (`config :foreman_server, :review`): `capture`, `analysis`
(set `analysis: false` to keep archiving but stop spending an agent run per
terminal run), `archive_root`, `agent` (`%{provider:, model:, effort:}` — the
reviewer is deliberately independent of the run's own provider), `evaluator`,
`evaluator_timeout_ms`, `evaluator_await_slack_ms` (default 5000: how long past the
timeout the evaluator waits for the run to end before it cancels it and archives what
the run produced), `evaluator_retry_backoff_ms`, `max_concurrent_analyses`,
`max_transcript_bytes`, `max_diff_bytes`, `max_comment_bytes`, `max_gap_beads`.

## Further Reading

- Command syntax: [CLI Reference](./cli-reference.md)
- Adding a Jido Harness provider: [docs/guides/adding-a-jido-harness-provider.md](./guides/adding-a-jido-harness-provider.md)
- Trying out Claude Projects (order, no-model checks, known issues): [docs/guides/testing-claude-projects.md](./guides/testing-claude-projects.md)

## Phase stall detection

Workflow authors can opt a phase into stall detection with `stall_detection`. `agent` detects no qualifying agent output; `messaging` detects no appended inbox/message progress. Example:

```yaml
phases:
  - name: wait-for-reply
    command: "/skill:verify"
    stall_detection:
      kind: messaging
      threshold_ms: 1800000
      policy: attention
```

Defaults: agent no-output = 900000 ms; messaging no-progress = 1800000 ms. Disable detector scheduling with `config :foreman_server, :stall_detection_enabled, false`. Do not use `0` or negative thresholds; validation treats those as malformed. A detected stall writes `RunStallReported`, updates `latest_stall` on run/phase/task projections, and appears in `foreman run get --format json`, MCP `foreman_run_status`, and API projection reads. Heartbeats alone are not progress.

## Outbound messaging delivery

`ForemanServer.Notifier` (supervised, started by default; `config :foreman_server, :start_notifier?, false` stops it) is the production producer of `Messaging.notify/2`. It subscribes to projection events (no replay) and maps them through the table in `ForemanServer.Notifier.Mapping`: run/jobsite failure and CI failing -> `failure`; run stall (`RunStallReported`, `RunFlaggedStuck`) -> `stall`; a blocked run (`RunBlocked`, the crash-loop detector's verdict), a not-met review verdict, an agent question, an approval request/expiry, PR changes requested and exhausted PR fix attempts -> `action_needed`; run or jobsite completed, PR ready for review and any other review verdict -> `run_update`. Rows match by event name (`RunFailed`, `JobsiteFailed`, `RunStallReported`, `RunFlaggedStuck`, `RunBlocked`, `RunCompleted`, `JobsiteCompleted`, `ReviewRecorded`, `QuestionOpened`, `QuestionExpired`, `ToolCallRequested`, `ToolCallExpired`, `PrReady`, `PrChecksChanged`, `PrReviewChanged`, `PrFixExhausted`) and, for some rows, a payload `match`: `ReviewRecorded` on `verdict`, `PrReviewChanged` on `review_decision` `changes_requested`, and `PrChecksChanged` only when `checks_state` is `failing` AND `source` is `watch` AND `change` is `digest` (an observation forced for the approval gate carries `source: "gate"`, and an evidence-only change such as a passing check added, removed or re-run carries `change: "evidence"`; neither notifies, so one failing set is announced once; an event with no `source` or `change`, written before they existed, no longer maps); an event Foreman does not produce simply never matches. A PR is announced by `PrReady`, which every PR a run opens records (AutoPR, a stacked phase PR, another repository's PR, the Create PR button); `PrCreated` is only the button's audit fact and is deliberately unmapped, so one PR is announced once. Cancelling a run or jobsite (`RunCancelled`, `JobsiteCancelled`) is not announced back, and neither is the completion of the jobsite a PR fix thread runs in (the PR's own events report the fix). Extend or override rows with `config :foreman_server, :notifier, rules: [%{event_type:, class:, severity:, level: :blocked | :progress, subject:, key_fields: [...], body_fields: [...], match: %{field => [values]}, url_field:}]` (configured rules win; a malformed rule raises at startup). Per project, the `notification_preference` setting (`every_turn`, `blocked_only` (default) or `off`) filters by level: `blocked_only` delivers only failures, stalls, blocked runs, needs-input, approvals, CI failing and review not met; `every_turn` also delivers progress rows and enables the `run_update` class for that notification; `off` delivers nothing. `run_update_rate_limit_ms` is enforced by the Notifier: at most one `run_update` per run per window, so a run's "PR ready for review" and its "Run completed" share one window. Replays collapse through the `dedupe_window_ms` check because the correlation id is a digest of the event type and the rule's `key_fields`. Notification events never carry a secret: the recipient is the label `default` and Slack/webhook destinations are resolved from config by the dispatcher (a Slack or webhook recipient is never used as the URL). There is no desktop-push provider.

Enable outbound Telegram/Slack/webhook delivery with `config :foreman_server, :messaging`. Runtime config keys: `enabled`, `provider`, `event_classes`, `dedupe_window_ms`, `run_update_rate_limit_ms`, `telegram: [token:, chat_id:]`, `slack: [webhook_url:]` and `webhook: [url:, secret:, allow_insecure_http:, allow_private_hosts:]`. `ForemanServer.Messaging.notify/2` never calls provider HTTP directly; it persists notification lifecycle state. The supervised dispatcher starts after `CommandRouter`, performs restart catch-up from the event log, subscribes to projection events, redelivers notifications with no durable terminal outcome (an in-flight attempt or a retryable failure is retried; only a recorded success or a non-retryable failure is skipped), guarantees at most one delivery per notification within one dispatcher process lifetime even if both catch-up and a live projection event observe it, and records redacted success/failure state. A catch-up or subscribe failure crashes the dispatcher under supervision rather than silently dropping live/replay delivery. Delivery failure is notification state only; it must not turn a healthy run into failed.

**The webhook provider.** `webhook: [url:, secret:]` POSTs one `foreman.notification.v1` JSON document per notification to `url` (a literal URL or `{:system, "ENV"}`). When `secret` is set the request carries `x-foreman-signature: sha256=<hex>`, the HMAC-SHA256 of the exact body bytes keyed by the secret. Every request carries `x-foreman-delivery: <notification id>`, which a receiver can dedupe a redelivery on. A 2xx answer is delivered; 429, 5xx and transport errors are retried (by the dispatcher's restart catch-up); other statuses are final. The URL is checked, never trusted: it must be `https`, carry no userinfo (`https://user:pass@host`) and name a public host, not loopback, link-local (`169.254.169.254`, the cloud metadata address, included), RFC 1918, carrier-grade NAT or `localhost`. A receiver on plain http or on your own network needs the explicit opt-out, `webhook: [url: "http://10.0.0.5/hook", allow_insecure_http: true, allow_private_hosts: true]` (`FOREMAN_NOTIFY_WEBHOOK_ALLOW_INSECURE_HTTP=true` / `FOREMAN_NOTIFY_WEBHOOK_ALLOW_PRIVATE_HOSTS=true` when the URL comes from `FOREMAN_NOTIFY_WEBHOOK_URL`; a local `http://127.0.0.1` sink needs both). The rules run when the config resolves (no network: the URL as written, numeric spellings such as `127.1` included) and again right before each send, because a `{:system, "ENV"}` URL is only known then and DNS can change: every address a host name resolves to must be public. An unsafe URL fails the delivery without sending anything (`{:unsafe_url, :webhook_destination, :insecure_http | :userinfo | :private_host}`; the refusal never echoes the URL, which may hold a token); a host name that cannot be looked up fails it retryably. A resolver that answers differently to the HTTP client's own lookup (DNS rebinding) is not defended against: the URL is operator-configured, so these rules harden a deliberate setting rather than guard an injection boundary. The default HTTP client verifies the receiver's certificate and host name against the system CA store (exercised against a real TLS endpoint in `http_client_test.exs`); a receiver with a private CA needs that CA in the system store.

**The Slack provider.** `slack: [webhook_url:]` (a literal URL or `{:system, "ENV"}`; `FOREMAN_NOTIFY_SLACK_WEBHOOK_URL` sets it) is held to the webhook's URL rules with none of its opt-outs: `https`, no userinfo, a public host (Slack serves https from public hosts only). The rules run when the config resolves (`{:unsafe_url, :slack_destination, :insecure_http | :userinfo | :private_host}`, or `{:invalid_field, :slack_destination, :webhook_url}` for a value that is not an http(s) URL) and, because a `{:system, "ENV"}` URL is only known then and DNS can change, again right before each send. A refusal never echoes the URL: its path is the Slack credential. A host name that cannot be looked up fails the delivery retryably.

**Environment variables and the one-provider rule.** `FOREMAN_NOTIFY_WEBHOOK_URL`, `FOREMAN_NOTIFY_TELEGRAM_BOT_TOKEN` + `FOREMAN_NOTIFY_TELEGRAM_CHAT_ID` and `FOREMAN_NOTIFY_SLACK_WEBHOOK_URL` each switch delivery on for every event class with no run-update rate limit. The node has one provider, so at most one of the three groups may be set: a mix, or only one of the two Telegram variables, aborts boot with an error naming the variables (never their values). Unset leaves any `config :foreman_server, :messaging` alone.

**Verification status.** The webhook provider is verified end to end against the live harnesses' local webhook sink. Telegram and Slack delivery has only been exercised against fakes (the provider adapters and the URL/boot rules are unit-tested); it has **not** been verified live against Telegram or Slack, so treat a first real delivery as unproven (tracked as `foreman-mivo7`, deferred). The negative path was run live with deliberately fake credentials (`scripts/e2e/notifier_live_negative.sh`, `docs/acceptance/notifier-live-negative-run.md`): the real Telegram host answered a fake token 401 and the real Slack host a fake webhook 404, each recorded as a non-retryable `NotificationDeliveryFailed` (`telegram_http_401`, `slack_http_404`), the fake values appeared in no event, log or doctor answer, and a half-set Telegram pair aborted boot. That run delivered nothing and proves nothing about a successful delivery.

**Is it working?** `foreman doctor` (`GET /api/doctor`) has a `notifier` row: `ok` when notifications are off ("Notifications are off") or on and running (with the counts since the server started: enqueued, and skipped by reason: `preference`, `messaging_disabled`, `pr_fix_jobsite`, `rate_limited`), `warn` when messaging is enabled but its config is invalid (the reason, redacted, never the URL), the notifier or the dispatcher process is stopped, or events were refused since the server started. A notification is "enqueued" when the Notifier hands it to the dispatcher; whether it was delivered is the `NotificationDeliverySucceeded` / `NotificationDeliveryFailed` events on its stream (and the run detail's notification list).

## PR watching and auto-fix

Foreman watches the pull requests its runs open and can start small, bounded
"fix threads" on them. Nothing here ever merges: the merge gate
(`foreman run approve-merge`, `foreman run merge`) stays operator-only, and no
MCP tool, auto-fix policy or background reactor can approve or merge a PR. What the
watcher can do is take an approval back: a head it records that differs from the
approved one voids that approval and holds the gate again (see `run approve-merge`
under "Runs"); a fix push to an approved PR therefore needs a
fresh operator approval of the new head.

**Observation.** `ForemanServer.PrWatcher` is on by default
(`config :foreman_server, :pr_watcher, enabled:`; `FOREMAN_PR_WATCHER_ENABLED=false`
stops it). It reads each PR (checks, review decision, comments, unresolved
threads, merge conflicts) and folds changes into the run's PR projection as
`PrChecksChanged` / `PrReviewChanged` events. A checks event carries every check of the head GitHub reported (up to 100: name, kind, state, conclusion, workflow, start and completion time) and an evidence digest, so a passing check that is added, removed or re-run is recorded even though the failing set is unchanged; such an evidence-only change does not send a notification. This evidence is stored in the PR's watch record (an `evidence` sub-record, which also holds a recorded failure to signal the PR as ready); since Phase 1 PR 8 `foreman run prs` shows it (see "Reading" below). A conversation comment written by a
bot (a GitHub Bot actor: a review bot's walkthrough, a coverage report) is not
counted as a comment: it is not in the review event's `comment_ids`, does not enable
Address comments and does not raise the comment count. `gh pr view` names an author by
login only, so for a PR with conversation comments each read adds one `gh api graphql`
call that asks GitHub which authors are Bots. A third-party commit status (a review
bot's `CodeRabbit` status) is still part of the checks roll-up exactly as GitHub reports
it: while it is pending the PR's checks state is `pending` (which only shortens the poll
interval below), and a failed one is a failed check. Two things trigger a read:

- a polling monitor, `ForemanServer.PrMonitor`, **opt-in** with
  `FOREMAN_PR_MONITOR_ENABLED=true`. It needs the `gh` CLI installed and
  authenticated on the server host. Polling is adaptive per PR: 30 s while checks
  are pending, 60 s within ten minutes of a change, 5 minutes when stable
  (`:pr_monitor_interval_ms`), 15 minutes after a day idle, with jitter, a
  per-tick cap (`:pr_monitor_max_per_tick`, 25), a floor between ticks
  (`:pr_monitor_min_delay_ms`, 1 s) and back-off on failures or rate
  limits;
- `POST /webhooks/github` (needs `FOREMAN_GITHUB_WEBHOOK_SECRET`). Subscribe the
  webhook to `check_run`, `check_suite`, `pull_request`, `pull_request_review`,
  `pull_request_review_comment`, `pull_request_review_thread` and `issue_comment`.
  A delivery only makes the record current sooner. A check, review, review-comment,
  review-thread or PR `issue_comment` delivery, and a `pull_request` `synchronize`,
  `ready_for_review` or `converted_to_draft` one, only asks the watcher to read the
  PR: the observation a poll runs records what changed. A `pull_request` `closed` or
  `reopened` delivery, or any other action on a conflicted PR, appends `PrUpdated`
  itself. The signature is still mandatory and unknown PRs are ignored.

`foreman doctor` (`GET /api/doctor`) has a `pr_observation` row that says what can show a head change, a new check result or a report without anyone approving: the watcher (`FOREMAN_PR_WATCHER_ENABLED`, on by default), the monitor (`FOREMAN_PR_MONITOR_ENABLED=true`) and whether `FOREMAN_GITHUB_WEBHOOK_SECRET` is set (never its value). It is `ok` while the watcher is on, whatever the monitor and webhook say, and a `warn` ("PR watcher is off: fix pushes and PR events are not observed") when the watcher is off, which `foreman doctor --strict` fails on. The merge gate does not depend on any of them: an approval re-reads GitHub. Since Phase 1 PR 4 the row also lists each non-archived project that has `required_checks` set (`gated project <name>: ...`, with a line when the idempotency store is not durable and one saying a PR with more than 100 checks is read from the newest 100 only), and it is a `warn` when such a project exists and neither the monitor nor the webhook is on (`Gated project(s) <names>: neither the monitor nor the webhook is on, so a head or check change is not observed`, taking precedence over the watcher states) or when the projects cannot be read (`Gated projects could not be read: <reason>`, taking precedence over everything).

A PR read that GitHub answers with a shape Foreman does not understand fails with the typed `{:gh_unexpected_payload, _}` instead of recording a default: for example a check run with status `COMPLETED` but an absent or zero `completedAt`, a check with a blank name, or a status context with a blank context. Nothing is recorded from that read, and an approval whose own read of the PR fails this way is refused with that error (retry once GitHub answers normally). Read from the source, not observed against a live PR.

**Required checks and the evidence waiver (Phase 1 PR 4).** `required_checks` is a project setting naming the checks a PR must show: `foreman project update --required-checks '[{"name":"build","kind":"check_run"}]' <project-id>`. It is a JSON array of at most 20 entries; each has a `name` (at most 200 characters), a `kind` (`check_run` or `status_context`) and, for a `check_run` only, an optional `workflow` and `allow_skipped` (`true`; the default is `false`). `'[]'` turns the gate on with no checks, and unset (the default) or `--clear required_checks` turns it off; `foreman project settings <project-id>` prints it. **Since Phase 1 PR 8 it decides approvals**: with it set (`[]` included) `approve-merge` is refused unless the PR's evidence is eligible or waived ("Approval evidence" below); unset, no evidence is read or refused, but `approve-merge` needs `--acknowledge-gate-off` and records it as `gate_off_acknowledged` on the approval (the other refusal such a project can still meet is `{:policy_unavailable, _}`, for a run or project the server's read model does not know). It also changes what the watcher records (every `run.pr.checks` carries the policy and its version, and a policy change records one evidence-only checks event even with no new check) and what the doctor row shows. It is operator-only: `foreman_project_settings_update` over MCP refuses it (`Unknown arguments: required_checks`; naming it in `clear` is `operator_only_setting`) and the coordinator cannot set or clear it. Setting it, `[]` included, through `project update` or `project register` is refused `{:store_not_durable, note}` (HTTP 422) while `:require_durable_store_for_gating` is on and the idempotency store is not durable ([Restart recovery and external effects](#restart-recovery-and-external-effects)); clearing it is never refused.

The server has a pure evaluator, `PrEvidence.evaluate/2`, that turns the recorded checks into a status (`off`, `eligible`, `ineligible`, `waived` or `unknown`) and reasons (`no_checks_configured`, `missing`, `failing`, `pending`, `stale`, `skipped`, `other_sha`, `checks_truncated`, `findings_absent`, `findings_malformed`, `findings_legacy_format`, `findings_other_sha`, `risk_missing`, `risk_other_sha`, `risk_high`, `evidence_unreadable`). Since Phase 1 PR 8 the approval gate calls it and `foreman run prs` shows its answer. Since Phase 1 PR 6 the server also records a risk level per PR head (`LOW`, `MEDIUM` or `HIGH`, from the size and paths of the diff read from GitHub, the checks, the review findings and the review agent's judgement, by rubric version `1`) in the PR's watch record (`evidence.risk`; since Phase 1 PR 7 it is posted on the PR as a comment for a gated project, below), and the evaluator adds `risk_missing` (no record) and `risk_other_sha` (a record for another head), neither waivable. **A recorded `HIGH` risk level refuses the approval:** the evaluator adds `risk_high` for a risk record on the decided head whose level is `HIGH`, and an operator can waive it with a recorded reason (`foreman run waive-evidence --waive risk_high`); `MEDIUM` and `LOW` refuse nothing. The rubric reads `HIGH` for required checks that are not passing, waived or unreadable, a missing or unusable findings block, no risk judgement from the review, unresolved critical or major findings, no recorded base branch, a sensitive path and a PR above the size thresholds, so a PR refused for a check or findings reason also carries `risk_high`, and a waiver for that reason makes it approvable only when the same waiver names `risk_high` too; a review that left no judgement block is `HIGH`. The PR comment and the report are advisory. The review findings of the reviewed head are recorded in the PR's watch record (`evidence.findings`) by the finalising executor, and the evaluator adds `findings_absent` (no block, or the engine could not run), `findings_legacy_format` or `findings_malformed` (the block is unusable) or `findings_other_sha` (recorded for another head than the one decided); a recorded block on the decided head adds no reason, and unresolved critical or major findings add none of their own either: they are shown and raise the risk level, which refuses (waivably) only when it reads `HIGH`. An operator waives the waivable reasons with `foreman run waive-evidence` (see `run waive-evidence` under "Runs"); the waiver is kept in the PR's watch record (`evidence.waiver`, shown by `foreman run prs`) and applies only to the head it was given for and while the policy is the version it was stamped with. Read from the source, not observed.

**PR report comment (Phase 1 PR 7).** For a project whose `required_checks` gate is on (`[]` counts: the gate on with no checks), the server posts the PR's risk report as ONE comment on the PR, written as the user whose GitHub token Foreman uses. It shows the risk level and what led to it, and its first line is a marker (`<!-- foreman:pr-report v1 run=... head=... digest=... -->`) that Foreman uses to find its own comment. It is posted when the risk is recorded (after the review, and again when the PR head moves); when the head moves the run's earlier comment is edited rather than a second one added, and a comment Foreman already wrote (for instance before a restart) is reused, not posted twice. A project with the gate off gets no comment. The comment is **advisory**: no approval or merge is refused because of the report or whether it was posted (an approval is refused when the risk RECORD for the head is missing, and when the recorded risk level is `HIGH` unless the operator waived `risk_high`, but never on the report itself), and since PR 8 `foreman run prs` and the dashboard show the report's status. The server redacts the project's secrets from the report and neutralises mentions, HTML, links and code fences. Redaction matches each secret's exact text, also with invisible characters (zero-width, combining marks) removed, in free text (finding descriptions, paths). A secret found in a closed field (a reason code, a check name, a rule name), in any form the scan knows (raw, escaped, invisible-stripped), makes the server refuse the report (`redaction_failed`) rather than post it, so a missing comment can mean a refusal, not a delay. A secret that appears in free text only split or encoded (base64, spaced, reversed) is NOT recognised and would be posted. A refused post (`redaction_failed`, `effect_refused`, `gh_failed` or `publisher_error`) is recorded in the PR's `evidence.report` and is never retried automatically; retry it with `foreman run publish-report <run-id>` (see `docs/cli-reference.md`), which republishes the report of the PR's current head and posts nothing for an ungated project. Foreman's own report comment does not count as new review activity on the PR. The publisher can be switched off with `config :foreman_server, :pr_report_publisher, enabled: false`. Read from the source and tests, not observed against a live PR.

**Approval evidence (Phase 1 PR 8).** For a project with `required_checks` set (`[]` counts), `foreman run approve-merge` is refused unless the PR's evidence for the head you named is `eligible` (every required check passed on that head, a findings record and a risk record exist for it, and the recorded risk level is `LOW` or `MEDIUM`) or `waived` (every reason that remained is waivable and covered by a waiver for that head under the current policy). Before it decides, the server reads the PR from GitHub again and records a fresh observation, so the decision is on what GitHub shows now, not on a stale poll; if that cannot be recorded the approval is refused `{:evidence_not_recorded, ...}` (retry) and the server counts it (telemetry `[:foreman_server, :merge_gate, :evidence_refused]`). A project with `required_checks` unset gets no evidence refusal, but it does not get a silent approval either: with the gate off nothing was checked, so `approve-merge` is refused (HTTP 422 `:gate_off_not_acknowledged`, "this project has no required_checks, so its merge gate is off and no PR evidence was checked; to approve anyway, acknowledge it: foreman run approve-merge --acknowledge-gate-off ...") unless you pass `--acknowledge-gate-off`; the acknowledgement is per approval and is recorded on the approval event as `gate_off_acknowledged: true`. The other refusal such a project can meet is `{:policy_unavailable, _}` for a run or project the server does not know. The refusal is HTTP 422, `{:evidence_ineligible, "<head>", ["<code>", ...]}`, with the reasons in `detail`. The codes: `no_checks_configured` (the gate is on with an empty list), `missing` (a required check was not reported), `failing`, `pending`, `stale` (a check's conclusion is stale, or the observation is not the one made for this approval: retry), `skipped` (a required check was skipped and `allow_skipped` is not set), `other_sha` (checks recorded for another head), `checks_truncated` (more than 100 checks, so the list is incomplete), `findings_absent` (no review findings block, or the engine could not run), `findings_legacy_format`, `findings_malformed`, `findings_other_sha`, `risk_missing` (no risk record), `risk_other_sha` (a risk record for another head), `risk_high` (the recorded risk level for this head is `HIGH`; waivable) and `evidence_unreadable` (the evidence record cannot be read, or the recorded risk level is not `LOW`, `MEDIUM` or `HIGH`; never waivable; an unreadable project policy is the separate refusal `{:policy_unavailable, _}`).

**What is NOT enforced.** The PR report comment is advisory, and the findings and the review agent's judgement are claims by the coding agent. The risk LEVEL passes at `LOW` or `MEDIUM`, refuses `HIGH` as the reason `risk_high` (waivable with a recorded reason) and refuses a level the server does not recognise as the never-waivable `evidence_unreadable`; unresolved critical or major review findings refuse only through that level (they are shown and raise it). Judge the rest yourself from the status below. `run merge` is unchanged: the evidence is decided at approval and the approval pins the head. The gate is per project and OFF unless `required_checks` is set (an approval on a gate-off project needs `--acknowledge-gate-off`). A waiver covers only the waivable reasons. The findings and the review agent's risk judgement are claims written by the coding agent, bounded below by what the server reads from GitHub (checks, changed paths and size, base branch): an agent that controls the review artifact can understate both, so the gate does not protect against it, and your approval is the control. A skipped or neutral required check does not pass unless its entry sets `allow_skipped`. An approval is a point-in-time decision: `run merge` re-checks only that the PR is open and that its head is still the approved one, not the checks, findings or risk again, so a check that turns red on the same head after approval still merges. Without the PR monitor or the webhook nothing observes a head change or a new check result until someone approves. Other known gaps (no command re-runs a review, evidence tested against a scripted GitHub, a status-context check has no creator) are listed in [`docs/decisions/phase-1-trustworthy-pr-delivery-exit.md`](./decisions/phase-1-trustworthy-pr-delivery-exit.md) ("Remaining gaps").

**Enabling the gate for a project (operator steps, in this order).** (1) `foreman init --force`, so the installed review prompts ask for the JSON findings and risk-judgement blocks (it overwrites the installed workflow manifests and prompts with the bundled ones, a locally edited installed prompt included); a run that completed before the refresh carries the older bullet format and reads `findings_legacy_format` (waivable, nothing re-runs it). (2) Switch the idempotency store to durable (`config :foreman_server, :jido_ecto, enabled: true` and `JIDO_CHECKPOINT_DATABASE_URL`, see [Restart recovery and external effects](#restart-recovery-and-external-effects)); otherwise setting `required_checks` is refused `{:store_not_durable, note}` and later approvals are refused too. (3) Turn the PR monitor on (`FOREMAN_PR_MONITOR_ENABLED=true`) or set up the webhook, if the status should show changes without an approval. (4) `foreman doctor`: read the `pr_observation` row and the `Phase 1 gating` line. (5) `foreman project update <project-id> --required-checks '<json>'`, then confirm with `foreman run prs <run-id>` that the first PR shows its `eligibility`. To turn it off again, `--clear required_checks`: the next approval reads the setting as unset, reads no evidence and is refused `:gate_off_not_acknowledged` unless you pass `--acknowledge-gate-off`. Read from the source, TRD section 13 and the exit record; the exit record has no evidence that these steps were taken in any deployment.

**What you can do about a refusal.** `failing`, `pending`, `stale`, `other_sha`, `checks_truncated`: fix CI, push or re-run the checks and approve again (the head must be the one you name; a push voids an approval anyway). `findings_*`: the review did not leave a usable findings record for this head; rerun the review outside Foreman's commands (no command re-runs the review of a completed run: `next_actions` says so with `command: null`) or start a new run, or waive a waivable one. `risk_missing` and `risk_other_sha`: the server has no risk record for this head; approve again, which observes the PR afresh, and if it persists the review recorded none; it cannot be waived. `risk_high`: the recorded risk level for this head is `HIGH`; read the risk rationale and the reasons in `foreman run prs`, fix the cause (a failing check, a missing or unusable findings block or judgement, unresolved critical or major findings, a sensitive path or a large diff each read as `HIGH`) and let the review record again, or waive it with a recorded reason. A PR refused for a check or findings reason is also `HIGH`, so waiving that reason alone leaves `risk_high` blocking: name `risk_high` in the same waiver. `evidence_unreadable`: the server cannot read the PR's evidence record; `{:policy_unavailable, _}`: it cannot read the project's policy (or does not know the run or project); see `unknown` below and do not waive. A project with no `required_checks` is refused `:gate_off_not_acknowledged` until you pass `--acknowledge-gate-off`. A failed, stuck, blocked or paused run can be reset (`foreman run reset`, also from the dashboard); `next_actions` offers `reset` only for such a run that also has a `findings_*` reason. **Waiving:** `foreman run waive-evidence --id <run> --approver <name> --identity <github:login> --head-sha <sha> --waive missing,skipped,risk_high --reason "<why>"` can waive only `no_checks_configured`, `missing`, `skipped`, `findings_absent`, `findings_legacy_format`, `findings_other_sha` and `risk_high`, only while the gate is still pending, only for one head and one policy version (a push or a change of `required_checks` voids it), and needs an allowlisted approver. NEVER waivable: `failing`, `pending`, `stale`, `other_sha`, `checks_truncated`, `findings_malformed`, `risk_missing`, `risk_other_sha`, `evidence_unreadable`.

**A new waiver replaces the old one.** Each `foreman run waive-evidence` REPLACES the PR's earlier waiver, so list every code still to be waived in one `--waive` (for a blocking check or findings reason, name `risk_high` in the same list). A `risk_high` waiver is bound to the risk record it was given for (its digest): any change of the risk record (base, findings, judgement text, check status) while the head stays uncovers `risk_high` again and you waive it again.

**`unknown`, and the server not starting.** A status of `unknown` means the server could not read what it needs, never that the PR is clean or that nothing is watched. In the status (`eligibility.status`) it is a policy or a checks record that cannot be read (reason `evidence_unreadable`); a recorded risk LEVEL that is not `LOW`, `MEDIUM` or `HIGH` is not `unknown`: it is `ineligible` with the never-waivable reason `evidence_unreadable`. At approval an unreadable policy is the separate refusal `{:policy_unavailable, _}` and an unreadable record is `evidence_unreadable`, and either way the approval is refused. When the read model itself does not answer, `GET /api/runs/<id>/prs` is HTTP 503 `{"error": "projection_unavailable", "status": "unknown", "run_id": "...", "cause": "timeout" | "noproc" | "crashed"}`, the MCP tool `foreman_pr_status` answers a tool error `projection_unavailable`, and the dashboard thread pane says "PR evidence unknown", instead of an empty PR list. At start-up the read model reads the whole event log ONCE; if that read fails it stops at once (`{:event_log_read_failed, reason}`, no retry) rather than serving an empty model that shows every run as absent, and its supervisor restarts it, at most 50 times in 10 seconds, after which the whole server stops. What you see: an error line `ProjectionStore: the event log could not be read: ...` in the server log for each failed start, 503/`unknown` answers while the read model is down, and, if the log stays unreadable, a server that exits; fix the event store and start it again. A log that reads fine but is empty (a new install) starts empty as before.

**Multi-repository runs.** A run that touched several repositories has one PR per
repository, and every PR is watched, polled and fixed on its own, addressed as
`{run_id, repo_id}` (`repo_id` is carried on the PR's events only for a
non-primary repository). A webhook or poll for repository b's PR updates b's PR
record only: it never changes a's PR state, watch record or merge gate. A fix
thread for a PR attaches that repository's checkout and that repository's
worktree, never another repository's.

**Reading.** `foreman run prs <run-id>` (HTTP `GET /api/runs/:id/prs`, MCP
`foreman_pr_status`) returns one record per PR: URL, status, head SHA (as the watch last
recorded it: the commit you review and name in `approve-merge --head-sha`; the server
checks it against GitHub, which is the authority), checks state, failing
checks (at most 100; `failing_truncated` says when cut), review decision, comment count (conversation comments written by people),
whether it is still watched, fix counters
(`ci`, `comments`, `conflicts` attempts and what is in flight) and the merge gate. Since Phase 1 PR 8 each record also has
`eligibility` (`status` `off|eligible|ineligible|waived|unknown`, `reasons` and `waived`, each `{code, subject, detail}`, `policy_version`: what an approval would be decided on, before the fresh observation the approval makes), `checks`, `findings`, `risk` (`level` `LOW|MEDIUM|HIGH`, `rubric_version`, `rationale`, `instructions`), `waiver` (`codes`, `reason`, `waived_by`, `applies` and, when it does not, `ignored_because` `other_head|policy_changed`), `report` (`status`, `comment_url`, `superseded`), `delivery_issue` and `next_actions`. Each evidence block has its own `head_sha`; `current` says it is for the PR's head and `stale` that it is for another head (a stale block never counts for the current head); `checks.old` marks an observation older than 15 minutes (display only: age is not a reason). `next_actions` lists what you can do, from a closed set: `fix_ci`, `rerun_review` (no command), `waive` (only for a waivable reason not already covered, while the gate is pending), `publish` (the report was not published) and `reset` (only when the run is failed, stuck, blocked or paused AND a `findings_*` reason is present); it is advice and decides nothing. Text that came from an agent or GitHub (finding descriptions, check names, waiver reasons) is untrusted: it is cleaned of control and bidirectional characters and cut, and still must not be pasted into markdown or HTML unescaped. A PR of a gate-off project shows `eligibility.status` `off`. If the read model does not answer the request is HTTP 503 `projection_unavailable` (see `unknown` above).

**Fix threads.** `foreman run fix-ci|address-comments|resolve-conflicts <run-id>
[--pr <url>] [--note <text>]` starts a follow-up run that checks out the PR head
branch, fast-forwards it to the remote (never force), lets the agent fix the
problem and pushes to that same branch (it queues behind full run slots like any run). A head branch that is checked out in the
repository's main worktree, or in a worktree with uncommitted changes, is refused
(`worktree_create_failed`) before anything is moved or committed. PR comments, review text and CI logs are
untrusted and are passed to the agent inside a fence it cannot close. The agent is
the one the run used: its provider, model, harness approval mode (`WorkerSessionBound` records
all three with the session id) and, when the fix runs at the same working-directory path as the
run (a cleaned-up worktree is recreated there), its provider session, which the fix resumes
(`PrFixStarted.resumed_session`; the run is `PrFixStarted.fix_run_id`).
Without the approval mode a resumed headless Claude runs in its interactive permission mode and
cannot edit a file or run a command, so the fix would end `no_change`; a phase that set none, or
`prompt` (a fix thread has nobody to answer a per-call approval), leaves the harness default. A
run with no recorded provider session uses `config :foreman_server, :pr_fix, agent:` (no approval
mode). Verified live with a real claude on a real PR: `docs/acceptance/live-claude-prfix-resume.md`.
The `--note` text is redacted of the project's secret values (every secret-store value of 8 or more characters, whatever its name, plus secret-named environment variable values) before it is stored and before the agent sees it, like the coordinator's conversation text. Redaction lengthens the text, so a note close to the 2000-character cap that contains a secret can be refused as `invalid_note`; notes stored before this change are not rewritten.
`foreman run create-pr <run-id>` (or the workspace Create PR button) opens the PR when the run has none and puts it
in the merge gate like a run's own PR (`run.pr.ready`, with the head GitHub shows): approve it with `approve-merge` and merge it with `merge`; if GitHub cannot be read for that head the command fails with `pr_ready_signal_failed` and a retry resumes the open PR;
`foreman run watch-stop|watch-start <run-id> [--pr <url>]` pauses or resumes
watching one PR (a merged or closed PR is dropped automatically).

**Loop guard.** Per PR there is at most one fix in flight (of any kind), and a hard cap of
5 attempts per kind (operators included), and a fix that left the PR head unchanged is
recorded as `PrFixExhausted` (`no_progress`) instead of being retried. Exhaustion
is an event (`run.pr.fix_exhausted`), visible in `foreman run prs`. A fix that cannot
start, or whose start task crashes (the server logs the crash), ends as `failed` (the
`error_code` of its `PrFixFinished` is the typed start error, or `start_crashed`), so it
never keeps the PR in flight and the next request is accepted.

**Auto-fix is opt-in per project.** Set the `pr_auto_fix` project setting, e.g.
`foreman project update <project> --pr-auto-fix '{"kinds":["ci"],"max_attempts":2,"cooldown_seconds":300}'`
(kinds from `ci`, `comments`, `conflicts`; attempts 1..5; cooldown 0..86400 s).
Without it PRs are observed but never changed unless an operator asks.

**Verified against real GitHub.** Live webhook deliveries, force pushes to the PR branch, check re-run,
merge-conflict resolution, unresolved review-thread reads, the workspace PR action buttons and the
`pr_auto_fix` policy (off, on, bounded) were exercised on a real private repository
(`docs/acceptance/github-live-run.md`, `docs/acceptance/live-github-protection-ui-autofix.md`). A push
after `approve-merge` was observed on the build before foreman-ehxy6 (#650) to leave the gate approved
and the PR unmergeable (`approve-merge` could not be repeated); since #650 it voids the approval and
holds the gate again (see `run approve-merge`), which tests cover and no live run has re-checked. Resuming a Claude provider session from a new
directory is still unverified; pi sessions are bound to their working directory.

## Needs you: approvals and questions

Agents can need an operator decision. Both show up as `waiting_on_you` in the project Overview.

- **In-flight tool approvals (Claude, `approval_mode: prompt`).** The claude CLI is started with `--permission-prompt-tool`, pointing at Foreman's per-run permission endpoint (`POST /agent-permission/:run_id`, authenticated by a per-run token, not the operator token). Each tool call that would prompt is recorded as a request (`approval_delivery: inflight`) and the call BLOCKS inside the live session until the operator decides: approve lets that one call run (no phase re-run, same provider session), deny tells the agent it was refused, and after `approval_timeout_ms` (default 30 minutes) nobody answering denies it (`decided_by: system`, reason `timeout`). Decide with `foreman approvals approve|deny`, `tool.approve` / `tool.deny` on `POST /api/commands`, or the Approve / Deny buttons in the open thread's pane in the project workspace. A run that ends while a call is blocked expires the request and denies the call; a server restart kills the agent, and the requests it left are expired when the server starts (see the next bullet). A tool refused in flight is not re-requested by the post-hoc pause; the phase then fails as `permission_denied`. Set `config :foreman_server, :approvals, inflight: false` to keep Claude on the pause-and-re-run path; Foreman also falls back to it by itself for a claude CLI that does not know `--permission-prompt-tool` (see the next bullet); `inflight_base_url` overrides the URL claude uses to reach the endpoint (default `http://127.0.0.1:<port>`). The agent can only create requests: deciding is the operator-only `tool.approve` / `tool.deny` (never an MCP tool).
- **Blocked call: Stop, long waits, restarts, old CLIs.** While a call is blocked the thread's pane offers `Stop` (`run.cancel`: the request expires with reason `run_ended`, the agent is told "The run ended before the tool was approved") next to `Approve` / `Deny`. A call can stay blocked up to `approval_timeout_ms`: the permission stream carries its own idle timeout, so Cowboy's 60 s default no longer drops it (live: approved at 173 s). No request outlives its agent. After a server restart the agent is re-driven and asks again, and the request it left is expired at startup (reason `server_restart`); a request whose connection is killed is expired (`client_gone`); when a run ends, every in-flight request it still has is expired (`run_ended`), whether or not anything was waiting. Only the new request is actionable, and a late `tool.approve` / `tool.deny` of an expired one is refused with `{:tool_call_expired, <reason>}` (HTTP 422 on `/api/commands`) instead of finishing as `delivery_failed`. An approval that still reaches nobody (the agent died between the decision and its delivery) finishes with `outcome` `delivery_failed: <why>`; `GET .../approvals` and `foreman approvals list --format json` show it, and the expiry `reason`, on each request. A claude CLI that does not know `--permission-prompt-tool` is found out at launch: Foreman starts the CLI the phase will run (`FOREMAN_CLAUDE_CLI`, else `claude` on the PATH) with that flag and no value and reads its parse error (`claude --help` cannot tell: the flag is hidden from it). On `unknown option` it logs a warning and runs the phase on the pause-and-re-run path instead of failing it; when it cannot tell (no such CLI, no answer in 10 s, any other output) the phase asks in flight as before. The answer is not cached, so a CLI upgrade is picked up by the next launch.
- **Tool approvals.** When a phase's agent is denied tools (`permission_denied`), the run pauses with reason `awaiting_approval` and one request per tool is recorded (`pause_on_permission_denied`, default on; set `config :foreman_server, :approvals, pause_on_permission_denied: false` to fail the phase as before). List them with `GET /api/projects/:id/approvals` (`?status=all` for history), `GET /api/runs/:run_id/approvals` or the read-only MCP tool `foreman_approvals_list`. Decide with `POST /api/commands` `tool.approve` / `tool.deny` (payload `run_id`, `tool_call_id`). Each request reports `approval_delivery`: `resume_with_override` (pi, claude: the run is resumed with a one-phase `approval_mode` override per spike S2) or `live` (ACP providers; no production caller opens such sessions yet). `tool.approve` is unrelated to the merge gate (`merge_approve`, `run.pr.merge`), which stays operator-only.
- **Questions.** `GET /api/projects/:id/questions`, MCP `foreman_questions_list`, answer with `question.answer` (payload `run_id`, `question_id`, `text`), `foreman questions answer`, or in the project workspace: the **Questions for you** pane in the workspace's right column lists the project's open questions, oldest first, each with who asked, the run and an answer box with an `Answer` button. The button sends the same operator command (`answered_by` is `dashboard`). A blank answer is refused (`Write an answer first.`) and nothing is sent; so is an answer too long to deliver: the agent receives `Answer to your question <id>: <text>` as one steering message capped at 8000 characters, so the limit is 8000 minus the prefix (26 characters plus the length of the question id), per question. A question id is limited to 200 characters at `question.open` (longer is refused with `{:question_id_too_long, length, 200}` and nothing is recorded), so the limit is always above zero. The answer box's `maxlength` is that per-question limit, the workspace says `the answer is N characters; at most M can be delivered to the agent`, and `foreman questions answer` / `POST /api/commands` get `{:answer_too_long, length, max}` (HTTP 422) with nothing recorded (an answer recorded before this check that exceeds the limit can never be delivered: the server logs it once, marks it undelivered, shows `undelivered_reason` in the question list and sends an `Answer could not be delivered` notification; the question stays `answered`, and the remedy is `foreman thread steer --message <text> <thread-id>`); a question that was answered elsewhere or has expired is refused with that reason; a question answered or expired from anywhere else (the CLI, HTTP, the timeout) leaves an open page at its next refresh, and what you typed in an answer box stays there while the page refreshes. The answer reaches a run's agent as an E6 steering message (`message_id` `question:<question_id>`; written into the running session for claude), or is published on `com.foreman.reply.operator` for unscoped questions. An answer to a question whose run has already ended is recorded but cannot be delivered (the server logs `questions: answer to <id> was not delivered`) and the pane does not warn about it. A question nobody answers expires after its own timeout (the workflow's `operator_timeout_ms`, 5 minutes by default). An agent posting a question to `POST /webhooks/operator/ingest` with a `question_id` over 200 characters is refused with HTTP 422 `{:question_id_too_long, length, 200}` and nothing is recorded. Posting the same question twice is safe: the second delivery is deduped by the inbox but still opens the question (so a repeat delivery gets another chance to open a question whose first open failed; nothing retries a failed open on its own), and the question's expiry timer is armed only by the delivery that started it, never by a deduped repeat.
- **pi never asks.** pi has no per-tool permission prompts (its `--approve` flag only trusts project-local files), so it has nothing to approve: the harness's pi adapter accepts only `approval_mode` `default` and `auto_approve` and refuses `prompt` and `auto_edit` (`provider does not support normalized option value`), and Foreman reads a permission denial only from Claude's result record (`permission_denials`), so no request is ever recorded for a pi run, in flight or afterwards (`resume_with_override` above only ever applies to claude). Gating pi would take a pi extension (a `tool_call` handler); Foreman ships none, and the workspace shows no Approve / Deny for pi rather than pretend. Questions are independent of the provider: they come from agents that publish them (`POST /webhooks/operator/ingest`, the `com.foreman.operator.*` signal topic), and an answer is delivered to whichever run asked.
- **Timeouts.** Unanswered requests expire durably (`ToolCallExpired`, `QuestionExpired`) via `Approvals.Sweeper` (`:approvals` config: `tool_call_timeout_ms` default 30 min, `sweep_interval_ms`, `on_timeout: :surface | :deny`). Expired items show as `approval_expired` / `question_expired`. An in-flight request whose agent is gone does not wait for the sweeper: it expires at once with reason `run_ended`, `client_gone` or `server_restart`. There is no MCP tool to approve, deny or answer.
- **Undelivered answers.** An answer that was recorded but can never reach the agent (an answer saved before the delivery length cap existed and over it) is marked `QuestionAnswerUndelivered` and shows in the Overview as `answer_undelivered` while the thread is paused. Steer the run with a shorter message (`foreman thread steer`) to clear it.

**Approval scope.** An approval resumes the run with an `approval_mode_override` on the `run.steer` message (`auto_edit` for edit tools such as Write/Edit, `auto_approve` otherwise). The override applies to the next phase only (including command phases), but within that phase it is phase-wide: pi and claude have no per-tool grant, so approving one tool relaxes the approval mode for that whole phase. The post-hoc claude path was exercised live only for `approval_mode: prompt` (see the in-flight bullet above for the per-call path); the harness does declare `allowed_tools` for claude, which Foreman does not pass yet. Only the names `Exec.Agent` knows (`default`, `prompt`, `auto_edit`, `auto_approve`) are accepted as an override.

**Why the post-hoc grant is phase-wide.** This is a decision, not an omission. Approving always decides ONE request, but on the post-hoc path (`approval_delivery: resume_with_override`) Foreman maps the approval to an approval MODE, so the next phase may use every tool that mode allows. A per-tool grant is not available there: the override is shared by every provider, Claude's `bypassPermissions` skips all permission checks so an `allowed_tools` list cannot narrow it (pinned in `test/foreman_server/approvals/capability_test.exs`), and a per-tool field would have to travel through `run.steer`, `RunSteerQueued`, the pending-steering projection, `RunExecutor` and the jobsite launch and be proven against a live Claude. The per-call control for Claude is the in-flight path (`approval_mode: prompt`), which answers the one blocked call. The override is the optional `approval_mode_override` field of the `run.steer` payload: only `Approvals.Deliverer` sets it, the Run aggregate refuses any name outside `default`, `prompt`, `auto_edit` and `auto_approve` with `{:invalid_approval_mode_override, name}`, it is stored on `RunSteerQueued`, and the next launch applies it and consumes the message.

**Recovery.** On startup the deliverers re-deliver what may have been lost while the server was down or while a delivery died half way: approved calls that were never settled and denied calls whose run is still paused (all three delivery modes), and the answers to questions of runs that have not ended (running or paused). The commands are idempotent (deterministic ids), so an already-delivered decision is a no-op, and a run is resumed only while it still holds that decision's steer message, so an old decision never resumes a run that is paused for another reason. A live or in-flight decision is never answered twice; one whose delivery cannot be confirmed after a restart settles as `delivery_failed: :no_live_request`. An answer to a run that ended is not retried, and a question of no run is not republished (the bus reply has no durable delivery marker, so a replay would re-publish history). An approved call whose decision never settled shows in the Overview as `approval_delivery_failed` while its run is paused. The exception is an in-flight request still `requested` at startup: its agent died with the server, so it is expired (`server_restart`) instead of being left to ask nobody.

**MCP read tools.** `foreman_approvals_list` (`project_id` or `run_id`, optional `status`) and `foreman_questions_list` (`project_id`, optional `status`) return the same fields as the HTTP endpoints. They are read-only; there is deliberately no MCP tool to approve, deny or answer.
