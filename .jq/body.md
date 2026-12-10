Diagnostics for the chat-flow-shift-budget reds that are still red after #79150. No budget is raised and no product code changes.

## Changelog
- `webviews/test/chat-flow-shift-budget-browser.test.ts`: when a flow fails, it now prints what the page showed: the row count, whether the scroller mounted, the first 300 characters of body text, and the page's last 20 errors, warnings and crashes. This is for the intermittent chromium 120 s `pane.open` timeout, where no row ever draws.

## Observed (CI runs)
- **120 s timeouts:** I found 3 of them in 9 saved flow runs. They were thinking (twice) and typing+reload (once in a single run). All were chromium, all in `papercutChat.open` waiting for the first row, and the same flows passed in other runs. That points to one harness-side open hang, not a stall in a particular flow. The run at d2d0ac6724e did not hang, so the new print has not caught one yet.
- **compaction-steer 40 px (both engines):** a per-frame trace shows that at "compaction ends" the turn's Worked-for row and the live line are removed in a single frame, and the compaction row jumps 40 px up into their place. On the anchored list, `useListFolds` plays the turn-end fold (`turnEndFold.ts`) over this, and the judge skips `folding` rows. TanStackTranscript has no turn-end fold, so the drop shows as a 40 px jump.
- **background turn ends 1.3 px (chromium):** scrollTop holds and the dock holds, but every row wobbles ±1 px over about 10 frames, roughly 350 ms after the summary row replaces the live line. That points to a sub-pixel translate on the thread. Its source is not found yet.
- **send reply CLS 0.0139 (chromium):** follow judge 0 px. Not traced yet.

## Not run
- No fixes yet. Those come on this branch.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
