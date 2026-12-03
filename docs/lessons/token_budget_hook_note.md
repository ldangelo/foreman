# Token Budget Hook Note

The `token_budget_hook` redirects any request exceeding **40,000** tokens from `smart_router` to the `qwen-flash-next` model. This enables headless agent sessions that handle large contexts (66‑104k tokens) to fall back to a smaller flash model, ensuring they complete without hitting the `smart_router` 4,096‑token per‑turn limit.
