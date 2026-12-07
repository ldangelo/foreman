# Credential Scrub Proof – Impact Assessment

## 1. Scope
- **Modules / Files Modified**: `packages/foreman_server/lib/foreman_server/worker_environment.ex` (adds scrub logic and documentation). 
- **Call Sites Updated** (indirect impact): All launch paths that invoke `WorkerEnvironment.scrub_inherited/1`:
  - `packages/foreman_server/lib/foreman_server/coordinator/agent/harness.ex`
  - `packages/foreman_server/lib/foreman_server/overwatch/adapters/jido_harness_worker.ex`
  - `packages/foreman_server/lib/foreman_server/review/evaluator/agent.ex`
  - `packages/foreman_server/lib/foreman_server/exec/agent_runner.ex`
- **Tests Affected**: `worker_environment_scrub_test.exs`, `jido_harness_worker_env_scrub_test.exs`, and any test that sets or expects the four credential env vars.
- **Documentation**: `README.md`, `docs/user-guide.md`, `docs/cli-reference.md` reference credential inheritance; they need forward‑pointer updates (no new identifiers).

## 2. Impact
- **Runtime Call Sites**: The scrubbing occurs at the *last* hop before a worker is started. All workers now receive `false` entries for the four secret names unless a caller explicitly overrides them. This prevents accidental credential leakage.
- **Existing Workers**: Workers that previously relied on ambient server credentials without explicitly providing them will now see those variables unset (value `false`). Most workers do not need these credentials; those that do must now pass the token via the `env` map at launch.
- **Test Suite**: The two scrubbing tests already cover the new behaviour. Any test that manually sets those env vars will continue to pass because an explicit entry wins the merge. No other tests should be affected.
- **External Tools**: The CLI (`foreman`) does not expose the new env vars; no operator‑visible changes.

## 3. Risks
| Severity | Risk Description | Mitigation |
|---|---|---|
| **High** | A worker that silently relied on inherited `FOREMAN_API_TOKEN` for auth now fails to authenticate, causing downstream phase failures. | Ensure all launch points that need a token explicitly include it in the env map. The existing tests verify the intended behaviour.
| **Medium** | Documentation may become stale, leading operators to assume credentials are automatically inherited. | Add forward‑pointer notes in `README.md`, `docs/user-guide.md`, `docs/cli-reference.md` (documentation gate). No new identifiers introduced.
| **Low** | Mis‑use of `false` marker: a downstream component that treats any non‑nil value as “set” may mis‑interpret `false`. | The marker is documented and used only at the harness boundary; all existing code respects it (see `WorkerEnvironment.scrub_inherited/1`).

## 4. Test Plan
- Run full test suite for `foreman_server`:
  ```
  devbox run -- bash -c 'cd packages/foreman_server && MIX_ENV=test mix test --warnings-as-errors'
  ```
- Verify the two scrubbing unit tests pass (they already cover the core logic).
- Add a sanity test that launches a worker without explicitly passing a credential and asserts the worker fails auth only if it expects the token (no new test required; existing `jido_harness_worker_env_scrub_test.exs` covers this).
- Ensure no existing tests regress (especially those that set env vars explicitly). The test suite should remain green.

## 5. Rollback
- Revert `WorkerEnvironment.scrub_inherited/1` to a no‑op (return `env` unchanged).
- Remove the added calls to `scrub_inherited/1` in the four launch sites (or comment them out).
- Restore any documentation changes.
- Run the full test suite again to confirm the previous state passes.

*If any section lacks data, it is marked `Unknown` with explanation why.*