# Fix Report

## Root cause
Missing documentation describing `token_budget_hook` routing, `smart_router` configuration, and performance characteristics for headless agent sessions.

## Change
- Created file `docs/lessons/litellm-pi-headless-agent-settings.md` to document the settings and their effects. Rationale: provide needed guidance without altering code.

## Deviations from the plan
None.

## Tests
No automated tests exist for documentation changes. No failing check to run; verification is manual.

## Local verification
- Verified file presence: `ls -l docs/lessons/litellm-pi-headless-agent-settings.md` shows the new file.
- Content reviewed manually; matches plan specifications.

## Follow-ups
None. Documentation added as required.
