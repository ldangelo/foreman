## Review engine
Command: `coderabbit review --agent --base "main"`
Exit code: 0

## Rounds
### Round 1
Findings:
- Minor: Use a longer fence for the nested Markdown example. (docs/reports/foreman-foreman-vbfmo.13/PLAN.md)
- Minor: The 4,096-token setting limits generated output, not the input turn. (docs/lessons/headless_agent_settings.md)

**Fixed**:
- Updated `docs/reports/foreman-foreman-vbfmo.13/PLAN.md` to use ````yaml```` fences for the LiteLLM configuration block.
- Updated `docs/lessons/headless_agent_settings.md` to clarify that `maxTokens: 4096` caps generated output per turn.

**Declined**: None

## Fixed
- `docs/reports/foreman-foreman-vbfmo.13/PLAN.md`: replaced inner ```yaml fences with ````yaml fences.
- `docs/lessons/headless_agent_settings.md`: added comment to `maxTokens: 4096` clarifying its effect.

## Declined
- None

## Verification
Command: `true`
Exit code: 0

<!-- FOREMAN_REVIEW_FINDINGS_START -->
{"schema":"foreman.review_findings/1","reviewed":true,"findings":[{"severity":"minor","path":"docs/reports/foreman-foreman-vbfmo.13/PLAN.md","line":15,"description":"Use a longer fence for the nested Markdown example.","disposition":"fixed","source":"coderabbit"},{"severity":"minor","path":"docs/lessons/headless_agent_settings.md","line":22,"description":"Clarify that maxTokens caps generated output, not input turn.","disposition":"fixed","source":"coderabbit"}]}
<!-- FOREMAN_REVIEW_FINDINGS_END -->

<!-- FOREMAN_RISK_JUDGMENT_START -->
{"schema":"foreman.risk_judgement/1","level":"LOW","rationale":"Documentation changes are non‑code and low risk; fixes are straightforward fence updates and a comment addition."}
<!-- FOREMAN_RISK_JUDGMENT_END -->