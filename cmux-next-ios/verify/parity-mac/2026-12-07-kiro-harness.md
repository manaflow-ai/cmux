# Kiro Code (kiro-cli) harness & model picker support

- Section: Agents
- Mac sends: acpmux `_acpmux/harnesses`, `_acpmux/models`, `catalog.get`, `harness.health`, `harness.install`
- Phone: Model picker and harness selector read the same acpmux `_acpmux/harnesses` and model catalog entries
- State: works
- Notes: cmux#77108; Kiro is discovered by acpmux on PATH (`kiro-cli acp`) and listed in the shared model catalog (`web/services/model-catalog/overrides.ts` + bundled snapshot), so Mac and iPhone pickers both receive Kiro name, icon (`kiro`), and probed models over the existing acpmux RPCs.
