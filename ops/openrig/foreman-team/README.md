# ops/openrig/foreman-team/

An example [OpenRig](https://openrig.dev) rig that lets a lead "seat" hand work to Foreman and
report on it, without any credential the seat holds being able to approve, waive evidence or
merge. Design, evidence and limits: `docs/decisions/openrig-seat-bridge.md`. These files are
examples to copy and adapt, not something Foreman reads.

| File | What it is |
|---|---|
| `rig.yaml.example` | The rig: a lead (Codex), a builder and a reviewer. Only the lead has Foreman access. |
| `CULTURE.md` | Seat guidance: what the lead may and may not do. |
| `skills/foreman-delivery/SKILL.md` | The seat skill: the verbs, the procedure and the report format. |
| `bin/foreman-seat` | Wrapper that runs `foreman` with the seat token read from a mode-600 file. |

## Setup

1. Run a Foreman server that has both tokens. The operator token is `FOREMAN_API_TOKEN`, the seat
   token is `FOREMAN_API_SEAT_TOKEN`. Mint two different random values; nothing in the repo does it.
2. Put the seat token in `~/.foreman/seat-token` (mode 600). The operator token stays in your own
   shell, never in the seat's file, environment or rig spec.
3. Put `bin/foreman-seat` on the seat's `PATH` (or give the seat its absolute path). It runs the
   `foreman` CLI on `PATH`, or `FOREMAN_BIN`. Use a `foreman` build that has `run submit
   --auto-approve=false` and `task approve`.
4. Copy `skills/foreman-delivery/` and `CULTURE.md` next to your rig spec, fill in the bracketed
   parts of `rig.yaml.example`, and bring the rig up.

## How a bead moves

The lead submits with `--auto-approve=false`, so the task waits. You run `foreman task approve
<bead>`. When the PR is ready you run `foreman run approve-merge` at the live head SHA, then
`foreman run merge`. The seat does none of those; a seat asking for one gets 403 `role_forbidden`.

## Limits

A process running as the same user as the seat can read `~/.foreman/seat-token`. That token cannot
merge, so the exposure is bounded, but the file mode stops accidents, not a determined reader.
The seat skill was exercised with `fix` and `assess` workflows against a scratch repository, with
one Codex lead seat; see the decision record for what was and was not shown.
