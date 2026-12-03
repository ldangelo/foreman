# PLAN

## Verdict
- No code bug to fix. Task is documentation-only. No code changes required.

## Root cause
- N/A: The request is to add recommended LiteLLM and Pi settings for headless agents and an operator note about `token_budget_hook` behavior.

## Failing check first
- N/A: No failing test exists. Documentation can be verified by checking the presence of the new files.

## Edits
1. **Add documentation file** `docs/lessons/headless_agent_settings.md`
   - Create the file with the following content:
   ```markdown
   # Recommended LiteLLM & Pi Settings for Headless Agents

   ## LiteLLM configuration
   ````yaml
   litellm:
     model_list:
       - model_name: qwen-flash-next
         model_id: qwen1.5-1.8b
         max_tokens: 16384
         token_budget_hook:
           max_budget: 40000
           reroute_to: qwen-flash-next
   ````

   ## Pi `smart_router` settings
   ```yaml
   pi:
     smart_router:
       model: "any-model"
       maxTokens: 4096
       session_affinity: false
       classification_mode: every_request
   ```

   ## Effects on agent runs
   - Requests > 40k tokens are automatically rerouted to `qwen-flash-next`, which has a higher token limit.
   - `smart_router` caps per‑turn token usage at 4096, so any single turn that would exceed this is split or fails.
   - With `session_affinity: false` each turn is routed independently; no state is kept between turns.
   - Classification runs on every request, adding ~25 tok/s latency (≈75‑158 s for 3‑4 k token turns).
   - Prefix cache hit rate is ~93 %, reducing repeated token cost.
   ```
2. **Add short operator note** `docs/lessons/token_budget_hook_note.md`
   - Content:
   ```markdown
   # Operator Note: `token_budget_hook` behavior

   The `token_budget_hook` reroutes any request exceeding 40,000 tokens from the `smart_router` to the `qwen-flash-next` model. This ensures headless agents can handle large contexts (66‑104k tokens) by falling back to a smaller flash model.
   ```

## Verification
- After implementation, run:
  ```bash
  ls docs/lessons/headless_agent_settings.md docs/lessons/token_budget_hook_note.md
  ```
  Both files should exist with the exact content above.
- No test suite changes are required.

## Out of scope
- Do not modify any Foreman source code.
- Do not change any other documentation files.
- Do not alter LiteLLM stack repositories; only add the local documentation.
