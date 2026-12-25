# Ollama harness in the model picker

- Section: Agents
- Mac sends: acpmux `_acpmux/harnesses`, `_acpmux/models`, `harness.health`
- Phone: Model picker and harness selector read the same acpmux `_acpmux/harnesses` and model lists
- State: works through the shared RPCs; not checked on a phone
- Notes: acpmux adds `ollama` (OpenCode on Ollama's models, `cmux-tui/crates/acpmux/src/ollama.rs`) when OpenCode and Ollama are on the Mac. Signing in runs in a terminal on the Mac.
