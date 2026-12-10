Fixes for the chat-flow-shift-budget reds still open after #79150, plus diagnostics for the ones not yet understood. No budget is raised.

## Changelog
- `webviews/src/agent-session/acpmux/list/TanStackTranscript.tsx`, `list/useListFolds.tsx`: the TanStack list now plays the turn-end fold (`conversation/turnEndFold.ts`) as the anchored list does. It reads the rows before the commit (`BeforeCommit`), plays the fold after it, and settles it when the session changes or the list unmounts. Without it, a turn's Worked-for row and live line dropped in one frame, and the next row (the compaction row in compaction-steer) jumped 40 px up into their place.
- `webviews/test/support/papercutChat.ts`: `open()` now fails with a message that names the missing first row and includes what the page showed (row count, whether the scroller mounted, body text) and what it said (page errors, console errors and warnings, crashes, failed requests). Before, it failed with a bare timeout.
- `webviews/test/chat-flow-shift-budget-browser.test.ts`, `test/support/chatFlowShiftBudget.ts`: when a flow fails, the test prints the page state. Each step's line also names the boxes behind its layout-shift score: each source's row, from and to, largest first.

## Observed (CI runs)
- **compaction-steer 40 px (both engines):** a per-frame trace before the fix showed the Worked-for row (40 px) and the live line vanishing in one frame, and the compaction row moving from 199 to 159. The turn-end fold is what covers this on the anchored list. With the fold ported, compaction-steer reads 0 px at every step and passes in both chromium and webkit (it failed at 40 px at d2d0ac6724e).
- **120 s `pane.open` timeouts (chromium):** 3 of 9 saved flow runs hit one (thinking twice, typing+reload once). All were in `papercutChat.open` waiting for the first row, and the same flows passed in other runs, so it is one harness-side open hang. Its cause is still open; the new message is there to name it the next time it happens.
- **send reply CLS 0.0139 (chromium):** the sources name the live line (`thinking-live`), pushed down about 35 px four times (264→299→334→368) as the reply's lines stream in above it. The follow judge reads this as following, so it shows 0 px stray. It was 0 before #75544 and 0.0134–0.0139 after, so it comes from the TanStack list. The same row scores 0.0025 in thinking and background and 0.0039 at compaction ends, which is under budget there. Still open.
- **background turn ends 1.5 px (chromium):** the sources name the dock. When the background run's tray ghost collapses, the dock shrinks from 125 to 90 px in two steps, and the rows follow it back by 1.5 px. Still open.
- **typing clear draft 67 px:** that is #79150's fix, which is not on this branch.

## Not run
- The 120 s hang did not happen in the run at this head, so the new message has not yet named its cause.
- No before/after video yet.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
