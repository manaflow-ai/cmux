# Race models on one task and compare results

- Section: Agent chat
- Mac sends: `_acpmux/race/start`, `list`, `cancel`; parent-scoped `mux/race` records
- Phone: chat menu → Model race. Choose a task, candidates and reviewer, browse recent races and results, cancel running, reviewing or failed races, retry pending cleanup, and open the winning chat or a candidate's chat.
- State: partial
- Notes: cmux#34478 uses the existing AcpmuxHub and chat-tab opener. FlowSuite `agent-model-race` selects AgentRaceTests, AgentRaceLiveTests and AgentModelRaceUITests. The tests cover live updates during list reads, coalesced refreshes, reconnect, post-attach refresh, and pending cleanup. DEBUG fixtures cover compose, running, reviewing, completed, failed and cleanup states. Compilation, simulator interactions and screenshots remain pending. acpmux on the Mac owns race execution, review, isolation and cleanup. Grouped native controls and standard navigation follow the existing chat sheets. Private reference `apps/codex-mobile/live/agents-sheet-active-completed.png`.
