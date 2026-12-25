# Saved effort for new Codex models

When a model is missing from the curated catalog, start_defaults checks the cached Codex model list. It keeps a saved effort if that model advertises the level. This adds no probe or file read. The regression test is new_codex_model_keeps_a_saved_effort_only_when_advertised.
