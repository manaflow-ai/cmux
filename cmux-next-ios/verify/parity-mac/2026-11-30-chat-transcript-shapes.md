# Agent chat transcript shapes: Worked for / Working for folds, display groups, thought lines, run words (cmux#68870)

- Section: Agent chat
- Mac sends: nothing new (acpmux `session/update` records; the Mac page shapes them in `conversation/toolGroups.ts`, `turns.ts`, `thoughtRowModel.ts`)
- Phone: `CmuxMobileAgentChat` `ToolRuns.swift` (`ToolRunGrouper`, `ToolRunClass`, `ToolWording.runLabel`, `ThoughtHead`), `TurnDisplay.swift`, `ChatTranscriptRows.swift`, `WorkedFold.swift`
- State: done
- Notes: Both read the shared fixtures in `cmux-tui/crates/acpmux-book/src/translate/fixtures/` (`display-groups-cases.json`, `transcript-words-cases.json`); `TranscriptParityTests` (kit) and `displayGroupCases.test.ts` / `transcriptWordsCases.test.ts` (page) fail when one side drifts. Left out: the Mac's command-action phrases ("Searched memory twice", `commandActions.ts`), the playful thinking verbs, the experiment arms other than the defaults.
