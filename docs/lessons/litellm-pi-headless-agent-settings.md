# LiteLLM Pi Settings Headless Agents

## Summary
- `token_budget_hook` routes requests > 40,000 tokens to `qwen-flash-next`.
- `smart_router` model entry caps `maxTokens` **4096** (unverified number from task description).
- Other LiteLLM entries use `maxTokens` **16384** (unverified).
- `smart_router` settings:
  - `session_affinity`: false
  - `classification_mode`: `every_request`
- Decoding speed ~25 tokens/s, so a 3‑4k token turn takes **75–158 s** (unverified).
- No backend queueing; prefix cache hit rate ~93% (unverified).

## Effect on Agent Runs
- Large‑context sessions (66‑104k tokens) are routed to the smaller `qwen-flash-next` model, reducing latency and cost.
- The 4k token cap on `smart_router` may cause incomplete tool calls when a turn exceeds the limit.
- Disabled session affinity makes each request stateless, preventing cross‑turn token reuse.
- Classification on every request ensures up‑to‑date routing decisions but adds overhead.
- High prefix‑cache hit rate improves performance for repeated prompts.

*All numeric values are taken from the task description and have not been independently verified.*