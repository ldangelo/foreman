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
| `verify-seat-gate.sh` | Read-only check that the seat credential is bounded on your server. |

## Requirements (read first)

- **A Foreman server with the credential split (#998) and a CLI with `run submit --auto-approve[=false]`
  and `task approve` (#1000).** Without #998 there is no seat gate: the seat credential would be the
  operator credential, and the promise below that a seat cannot approve or merge would be false.
- A server started with BOTH `FOREMAN_API_OPERATOR_TOKEN` (operator) and `FOREMAN_API_SEAT_TOKEN`, and the two
  values must differ (the server refuses an equal pair at boot).
- The seat token in `~/.foreman/seat-token` with mode exactly 600 (the wrapper exits 78 otherwise).
  The operator token stays wherever you already keep it; it must never be in that file or in a seat's
  environment. Keep one source for it, not two.
- `bin/foreman-seat` on the seat's `PATH` (or its absolute path given to the seat), and a `foreman`
  CLI it can find (`FOREMAN_BIN` to override).
- An OpenRig rig whose lead uses the wrapper.

**The seat path is unverified on your install until you run `verify-seat-gate.sh`.** It is read-only:
every check targets a project or run that does not exist. It prints one line per check and exits
non-zero if any expectation fails. A 401 where it expects 403 or 422 means wiring (a token missing or
wrong, or a server without a seat token), not the gate firing.

```
FOREMAN_API_URL=http://127.0.0.1:4766 FOREMAN_SEAT=/path/to/foreman-seat ./verify-seat-gate.sh
```

Per-machine values to substitute: the `agent_ref` and `cwd` paths in `rig.yaml.example`, the path to
the skill in `CULTURE.md`, and where `foreman-seat` lives.

## Setup

Short version below; `SEAT_INTEGRATION.md` is the one-page guide with the verification step and the pitfalls.

1. Run a Foreman server that has both tokens. The operator token is `FOREMAN_API_OPERATOR_TOKEN`, the seat
   token is `FOREMAN_API_SEAT_TOKEN`. Mint two different random values.
2. Create the seat token with `foreman seat-token generate` (add `--force` to rotate it). It writes
   `~/.foreman/seat-token` (or `FOREMAN_SEAT_TOKEN_FILE`) with mode 600 and never prints the value.
   Start the server with that file's content as `FOREMAN_API_SEAT_TOKEN`; the server reads it at boot, so
   restart it after a rotation. The operator token stays in your own shell, never in the seat's file,
   environment or rig spec.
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
