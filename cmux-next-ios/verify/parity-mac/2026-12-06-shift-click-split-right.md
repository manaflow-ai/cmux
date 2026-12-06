# Shift-click a link: it opens in the split on the right (terminal links and paths, agent chat links, Markdown and cmux pages, browser pages by `browser.links.shiftClick`; the link menu's Open Link in Split Right shows "Shift-Click")

- Section: Terminal
- Mac sends: nothing new; the app runs `browser.link.openInSplit` (a tab in the pane on the right, else a new split there) or opens a file in that pane
- Phone: none: a phone has no Shift key on a tap and shows one pane at a time, so there is no split to open into; a tapped link opens as before
- State: not from a phone
- Notes: Mac-only pointer and layout gesture. Tests: `LinkRouterSplitClickTests`, `TerminalPointerModsTests`, `ShiftClickSplitRightTests`, `BrowserShiftClickSplitRightTests`, `scripts/cmux-next/shift-click-split-live.py`.
