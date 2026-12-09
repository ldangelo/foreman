# Plan for Documentation of LiteLLM and Pi Settings for Headless Agents

## Verdict
- No existing implementation bug. The task is to add a documentation note. No code change to Foreman is required.
- The required change is the creation of a new markdown file under `docs/lessons/`.

## Root cause
- Missing documentation describing the `token_budget_hook` routing, `smart_router` configuration, and performance characteristics for headless agent sessions.

## Failing check first
- No test exists. Verification will be manual: after creation, the file should exist at the specified path and contain the described content.

## Edits
1. **Create file** `docs/lessons/litellm-pi-headless-agent-settings.md`
   ```md
   # LiteLLM and Pi Settings for Headless Agents

   ## Summary
   - `token_budget_hook` routes requests > 40,000 tokens from `smart_router` to `qwen-flash-next`.
   - `smart_router` model entry caps `maxTokens` at **4096** (unverified number from task description).
   - Other LiteLLM entries use `maxTokens` **16384** (unverified).
   - `smart_router` settings:
     - `session_affinity`: false
     - `classification_mode`: `every_request`
   - Decoding speed ~25 tokens/s, so a 3‑4k token turn takes **75–158 s** (unverified).
   - No backend queueing; prefix cache hit rate ~93% (unverified).

   ## Effect on Agent Runs
   - Large context sessions (66‑104k tokens) are effectively processed by the smaller `qwen-flash-next` model due to routing, reducing latency and cost.
   - The 4k token cap on `smart_router` may cause incomplete tool calls if a turn exceeds the limit.
   - Session affinity disabled means each request is stateless, preventing cross‑turn token reuse.
   - Classification on every request ensures routing decisions are up‑to‑date but adds overhead.
   - High prefix cache hit rate improves performance for repeated prompts.
   ```
   *All numeric values are taken from the task description and have not been independently verified.*

## Verification
- Run `git ls-files docs/lessons/litellm-pi-headless-agent-settings.md` and ensure the file is listed.
- Open the file and confirm it contains the sections and content above.

## Out of scope
- Do not modify any Foreman code or configuration.
- Do not change LiteLLM stack settings outside this repository (those changes belong to the `litellm-langfuse-stack` repo).
- Do not add additional documentation files.
- Do not run any tests or CI pipelines.
