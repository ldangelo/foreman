# Foreman project team (seat guidance; adapt the bracketed parts)

Read the repository AGENTS.md first and matching docs/lessons files before touching an area.

Current authorization:
- The lead may dispatch ONE Foreman run per authorized bead through `foreman-seat`, watch it,
  and report. BEFORE any Foreman command, read the `foreman-delivery` skill
  (<path to skills/foreman-delivery/SKILL.md>) and follow it exactly. Only beads and projects the
  operator names.
- The lead never approves, waives or merges; those are the operator's own commands.
  A 403 role_forbidden from Foreman is the gate working: report it, do not route around it.
- The builder and reviewer get no Foreman access and do no implementation in this repo.
- Outside the authorized project, triage only: no implementation, no Beads changes, no
  Foreman configuration changes.
The operator polls `foreman run list` / `foreman run prs <id>` directly; the queue report is secondary.
Commits, pushes and PRs made by a Foreman run are Foreman's, under the operator's gates;
the seat itself makes none.

Ask before EVERY commit. No commit, push, PR, merge, or automatic WIP checkpoint without
explicit operator approval, including when generic agent instructions suggest one.
