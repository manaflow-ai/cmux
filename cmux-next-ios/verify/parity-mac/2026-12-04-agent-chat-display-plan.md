# Agent chat shows what the Mac's chat shows (Normal detail: "Worked for" folds, grouped tool runs, no thoughts, footers)

- Section: Agent chat
- Mac sends: nothing new; the phone reads the same acpmux records and lays them out by the Mac pane's rules (`webviews/src/agent-session/acpmux/conversation/turns.ts` `shapeTurn`, `answerAt`, `steerDialogueIn`, `supersededFooters`, `isEmptyFooter`; `toolGroups.ts`/`runStretches`; `hiddenTools.ts`)
- Phone: `MacTurnFold.swift` (Worked for / Failed after / You stopped after folds, the answer and steers kept in sight, a steer's stretch footer), `MacToolRun.swift` (tool grouping and group labels), `TurnDisplay.swift` (no thought rows, allowed asks draw nothing), `AcpmuxRecords.isHousekeepingCall` (to-do tools, Codex sleep)
- State: partial
- Notes: held to the Mac by `ChatDisplayPlanParityTests` over the ten `webviews/test/fixtures/chat-display-plan/sim-*` transcripts and their `*.plan.json` (made by `webviews/scripts/chat-display-plan.ts` from the pane's own code). Not yet: the running turn's "Working for" line, Codex phases, MCP server labels, ToolSearch plumbing hiding, `$var` expansion in command labels, a lone diff edit's line (stays the snippet). Captures: the gallery's `mac-*` scenarios (`AgentChatGalleryUITests/testMacPlanLight`, `testMacPlanDark`).
