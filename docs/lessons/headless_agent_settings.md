# Headless Agent Settings

## LiteLLM configuration

```yaml
litellm:
  model_list:
    - model_name: qwen-flash-next
      model_id: qwen1.5-1.8b
      max_tokens: 16384
      token_budget_hook:
        max_budget: 40000
        reroute_to: qwen-flash-next
```

## Pi configuration

```yaml
pi:
  smart_router:
    model: "any-model"
    maxTokens: 4096  # caps generated output per turn to 4096 tokens (input tokens unaffected)
    session_affinity: false
    classification_mode: every_request
```

**Explanation**:
- Requests larger than 40,000 tokens are automatically rerouted from the default `smart_router` to the `qwen-flash-next` model, which supports a higher token limit.
- The `smart_router` caps per‑turn tokens at 4,096, ensuring that any single turn exceeding this threshold is split or fails.
- `session_affinity: false` disables stateful routing across turns.
- `classification_mode: every_request` runs classification on every request, adding ~25 tokens/second processing latency (≈75‑158 seconds for 3‑4 k token turns).
- The system shows a ~93 % prefix‑cache hit rate, reducing repeated token costs.
