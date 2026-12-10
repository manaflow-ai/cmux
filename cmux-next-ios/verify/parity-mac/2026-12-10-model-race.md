# Race models on one task and compare results

- Section: Agent chat
- Mac sends: `_acpmux/race/start`, `list`, `cancel`; parent-scoped `mux/race` records
- Phone: chat menu → Model race; task, candidates and reviewer; recent races and candidate results; cancel running, reviewing or failed races; open winning or candidate chats
- State: partial
- Notes: cmux#34478; native implementation uses the existing AcpmuxHub and chat-tab opener. FlowSuite `agent-model-race` selects AgentRaceTests, AgentRaceLiveTests and AgentModelRaceUITests. Stream-level cases cover live updates during list reads, coalesced refreshes and cancellation; scoped transport cases cover reconnect and post-attach refresh. DEBUG fixtures cover compose, running, reviewing, completed and failed states. Compilation, simulator interactions and screenshots remain pending; source fixtures are not execution evidence. Selection, review, isolation and cleanup remain owned by acpmux on the Mac. Existing retry and model controls remain available. Apple HIG Sheets checked; grouped native controls and standard navigation follow the existing chat sheets. Private reference: `apps/codex-mobile/live/agents-sheet-active-completed.png`.
