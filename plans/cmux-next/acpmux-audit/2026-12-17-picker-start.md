# Codex effort on the first prompt

Startup now reads the same cached, per-profile model list as the picker. A supported saved effort takes priority. When the catalog rejects a level, startup checks the open session's options for that model before using a fallback. This adds no probe or RPC. New Tab carries the effort resolved for its own model.

The regression cases cover new and existing models, changes to the advertised levels, and a session that knows more levels than the cache.
