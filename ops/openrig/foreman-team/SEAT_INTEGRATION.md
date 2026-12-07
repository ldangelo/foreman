# Seat integration: OpenRig seats talking to Foreman

One page from "no seat credential" to "the seat gate is proven on my install". Background and the
decision record: `docs/decisions/openrig-seat-bridge.md`. The rig layout is in `README.md` next to this file.

## What a seat can and cannot do

A seat holds the restricted **seat** credential, not the operator token.

- It may `GET`/`HEAD` any `/api` route and `POST /api/commands` for `task.create`, `run.cancel` and the
  `run.pr.fix_*` commands.
- It is refused (`403 role_forbidden`) on everything else, including the merge gate (`run merge`,
  `approve-merge`, `waive-evidence`) and `task.approve`.
- A seat cannot auto-approve: it submits with `foreman run submit --auto-approve=false ...`, and the
  operator runs `foreman task approve <id>`.
- The seat token is refused on `/mcp` and the dashboard. That is deliberate, so a seat never reaches an
  operator-only command through an MCP tool.

## Setup

1. Give the server both credentials: `FOREMAN_API_OPERATOR_TOKEN` and `FOREMAN_API_SEAT_TOKEN`. They must
   differ; an equal pair refuses to boot.
2. Mint the seat token: `foreman seat-token generate` (`--force` to rotate). It writes
   `~/.foreman/seat-token`, or `FOREMAN_SEAT_TOKEN_FILE`, with mode 600 and does not print the value.
3. Start the server with that file's content as `FOREMAN_API_SEAT_TOKEN`. The server reads it once at boot,
   so **restart it after every rotation**; until then the old token is the one it accepts and the new file
   gets `401`.
4. Seats call Foreman through `bin/foreman-seat`, which reads the token file at call time (it refuses a
   file that is not mode 600) and runs the `foreman` CLI on `PATH`, or `FOREMAN_BIN`.

## Prove it on your install

```bash
FOREMAN_API_URL=http://127.0.0.1:4766 \
FOREMAN_SEAT=<repo>/ops/openrig/foreman-team/bin/foreman-seat \
  <repo>/ops/openrig/foreman-team/verify-seat-gate.sh
```

It is read-only (every check targets a project or run that does not exist) and prints one line per check:
no credential and a wrong bearer are `401`, the seat can read, the merge gate and auto-approve are `403`,
and the seat dispatch path answers `422`. Any `FAIL` exits non-zero.

## Pitfalls

- **A stale `foreman` binary.** A CLI built before `run merge`, `run approve-merge`, `run waive-evidence`
  and `--auto-approve` existed prints a usage error with no `HTTP nnn` line, so those checks report
  `expected 403, got` (empty). Run `foreman --help` on the binary you pass in `FOREMAN_BIN`; it must list
  those verbs. The server and the token are not the problem in that case.
- **What the gate proves.** It proves the seat credential is bounded. It does not prove that a worker
  Foreman launches can call the API: workers get credentials only from the server's inherited environment,
  and no agent-scoped credential exists yet.
- **Never export the operator token under the CLI's name into the server's environment** (`FOREMAN_API_TOKEN`
  on the server process). Agents inherit the server's environment, and the CLI reads that name, so they
  would carry operator authority and the seat gate would not bind them.
- **Keep the token out of logs.** `foreman seat-token generate` prints only the file path; read the value
  into a variable (`SEAT=$(cat ~/.foreman/seat-token)`) rather than echoing it.
