Fixes for the chat-flow-shift-budget reds still open after #79150, plus diagnostics for the ones not yet understood. No budget is raised.

## Changelog
- `webviews/src/agent-session/acpmux/list/TanStackTranscript.tsx`, `list/useListFolds.tsx`: the TanStack list now plays the turn-end fold (`conversation/turnEndFold.ts`) as the anchored list does. It reads the rows before the commit (`BeforeCommit`), plays the fold after it, and settles it when the session changes or the list unmounts. Without it, a turn's Worked-for row and live line dropped in one frame, and the next row (the compaction row in compaction-steer) jumped 40 px up into their place.
- `webviews/test/support/papercutChat.ts`: `open()` now fails with a message that names the missing first row and includes what the page showed (row count, whether the scroller mounted, body text) and what it said (page errors, console errors and warnings, crashes, failed requests). Before, it failed with a bare timeout.
- `webviews/test/chat-flow-shift-budget-browser.test.ts`, `test/support/chatFlowShiftBudget.ts`: when a flow fails, the test prints the page state. Each step's line also names the boxes behind its layout-shift score: each source's row, from and to, largest first.

## Observed (CI runs)
- **compaction-steer 40 px (both engines):** a per-frame trace before the fix showed the Worked-for row (40 px) and the live line vanishing in one frame, and the compaction row moving from 199 to 159. The turn-end fold is what covers this on the anchored list. The red→green run is pending; see the comments.
- **120 s `pane.open` timeouts (chromium):** 3 of 9 saved flow runs hit one (thinking twice, typing+reload once). All were in `papercutChat.open` waiting for the first row, and the same flows passed in other runs, so it is one harness-side open hang. Its cause is still open; the new message is there to name it the next time it happens.
- **background turn ends 1.3 px and send reply CLS 0.0139 (chromium):** still open. The layout-shift sources are printed now to say which box moves.

## Not run
- The flow test at this head has not run yet.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
