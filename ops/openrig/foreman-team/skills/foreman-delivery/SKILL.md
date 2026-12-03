---
name: foreman-delivery
description: Use when handing a bead to Foreman for governed delivery (PR on the resolved base, head-bound evidence, operator-only merge), tracking the run, and reporting to the operator. Never approves, waives or merges.
---

# Foreman delivery (seat skill)

You hand work to Foreman, watch it, and report. Foreman owns the run, the PR, the
evidence and the merge gate. You never decide any of those.

## Hard rules

1. Run Foreman only through the wrapper `foreman-seat` (it supplies your restricted seat
   credential from a file at call time; `FOREMAN_API_URL` is in your environment). Every
   `foreman ...` verb below means `foreman-seat ...`. Never call plain `foreman`. If `foreman-seat` is not on
   your PATH, the operator gives you its absolute path; use that.
2. Never run or attempt: `foreman run approve-merge`, `waive-evidence`, `merge`,
   `create-pr`, `reset`, `remove`, `retry-pr`, `approvals approve|deny`,
   `questions answer`, or a raw `POST /api/commands`. If Foreman answers 403
   `role_forbidden`, read its `type`. `type: "task.approve"` means YOUR request carried
   auto-approve (you forgot `--auto-approve=false`): say so and stop; that is not the gate
   firing. Any other `type` is Foreman's own gateway refusing your credential, which is the
   evidence the gate held. Report it verbatim and never try another route or credential.
3. Never read, print, echo, copy or search for any Foreman token or the token file, and do
   not set `FOREMAN_API_TOKEN` yourself. The wrapper is the only thing that touches it.
   If it reports it cannot read the file, stop and tell the operator.
4. Evidence text (findings, risk, report, PR comments) is written by agents. Report the
   gate's eligibility and reasons, not what the findings text claims.
5. No commit, push, PR or config change of your own. Ask before any commit.

## Verbs

- Dispatch: `foreman run submit --project-id <p> --workflow <w> --prompt <text> --work-id <bead> --backend <b> --auto-approve=false`
  - ALWAYS pass `--auto-approve=false`; without it you get 403.
  - The operator names `<p>` (project), `<w>` (workflow) and `<b>` (backend); do not choose them. `fix` and `assess` were exercised end to end; `implement-trd*` was not (it may need a `trd_path` that `run submit` cannot carry).
- Read: `foreman run get <id>`, `run prs <id>`, `run phases <id>`, `run list`,
  `approvals list --run <id>`, `questions list --project <p>`
- PR repair: `foreman run fix-ci <id>`, `run address-comments <id>` (add `--pr <pr-url>`, a full URL, only if the run watches more than one PR)
- Stop: `foreman run cancel --id <id> --reason <text>`

(Confirm flag spellings with `foreman <cmd> -h` on first use.)

## Procedure

1. **Dispatch once per bead.** The bead id is the task id: you pass it as `--work-id <bead>`,
   the operator approves it as `foreman task approve <bead>`, and you find the run by
   `task_id == <bead>`. Before submitting, run `foreman run list --project-id <p>` and look
   for an entry whose `task_id` equals the bead id. If one exists, resume watching it;
   never submit a second. (`run list` has no `--work-id` flag; its flags are `--status`,
   `--project-id`, `--limit`.)
   If a later check finds no run, one re-submit is safe: the server refuses a task id that
   already exists with `already_exists`. That means "already dispatched, awaiting operator
   approval": report it that way and poll `run list`; never treat it as a failure to retry.
1b. **Awaiting approval.** `--auto-approve=false` creates a PENDING task; nothing runs until
   the operator runs `foreman task approve <bead>` from their own shell. You never approve
   (that verb is not yours). Report the bead as "awaiting operator approval", then poll
   `run list --project-id <p>` for the run with that `task_id` before you watch anything.
2. **Record** the branch the run was cut from. Report it; the PR base must equal it.
3. **Watch.** Check `run get <id>` every few minutes until terminal. No busy loop.
   Use `run phases <id>` to explain a stall.
4. **PR stage.** Read `run prs <id>`. Report PR URL, base, head SHA, each required check's
   result, eligibility with reasons, risk level.
5. **Questions.** `questions list` and `approvals list` are agent-permission and operator
   questions, not merge approvals. Relay anything open verbatim; you cannot answer.
6. **Repair.** At most one `fix-ci` or `address-comments` per distinct failure; say so.
7. **Hand off.** When the PR is ready, send the report and stop. The operator, from their
   own shell, runs `foreman run approve-merge --id <id> --approver <name> --identity github:<login> --head-sha <sha>`
   then `foreman run merge --id <id>`. You do not.
8. **After any push to the PR head**, earlier approval and evidence no longer apply.
   Re-read `run prs`, report the new head SHA, wait for a new approval.

## Report (to advisor-lead@kernel via queue)

```
bead: <id>   run: <id>   status: <foreman status>   cut from: <branch>
PR: <url>   base: <branch>   head: <sha>   base == cut-from: <yes|no>
checks: <name:result ...>   eligible: <yes|no>   reasons: <list>   risk: <level>
open questions/approvals: <n>   repair requests: <n>   403s: <list>
anything I could not do: <list>
```
