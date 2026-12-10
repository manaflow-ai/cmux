# Race models on one task and compare results

- Section: Agent chat
- Mac sends: `_acpmux/race/start`, `list`, `cancel`; parent-scoped `mux/race` records
- Phone: chat menu → Model race; task, candidates and reviewer; recent races and candidate results; Cancel and Open winning chat
- State: partial
- Notes: cmux#34478; native implementation uses the existing AcpmuxHub and chat-tab opener. Simulator verification is pending. Selection, review, isolation and cleanup remain owned by acpmux on the Mac. Existing retry and model controls remain available. Apple HIG Sheets checked; grouped native controls and standard navigation follow the existing chat sheets. Private reference: `apps/codex-mobile/live/agents-sheet-active-completed.png`.
