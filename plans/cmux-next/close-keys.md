# cmux-next: one close-key rule (Cmd-W, Shift-Cmd-W)

Lawrence 2026-12-05: "if user has a window with only chief, and presses cmd w or cmd shift w, we
should close that window. are there other similar edge cases like this you can think of that we
should fix?"

## The rule

Cmd-W (`closeTab`) and Shift-Cmd-W (`closeWorkspace`) that name no object (the keys, the menu
bar, the palette, an untargeted CLI or MCP run) ask one rule, `cmux-window-rules` `close_key`
(op `window_close_key`), through the key window table (`WindowKeyTable.install`,
`CloseKeys.route`):

1. The innermost transient thing that has the keys closes first. Palettes, popups, sheets, menus
   and tool windows (Settings window, DevTools window, Quick Look) take the key before the rule
   (`KeyRouter`, `WindowKeyTable.behavior`). The Chief panel (Cmd-I, floating or docked) hides.
2. Else, when the close would leave the window holding nothing a person can close (only its Home's
   Chief, only an empty workspace, nothing), the window closes as its close button does. The
   window keeps all it held as one closed group (Shift-Cmd-T, History, a Dock click bring it
   back), so nothing is lost and no question is asked.
3. Else the action's own handler runs: the focused tab or workspace closes, with its question for
   a running program and its undo toast. Home's rules stay: Cmd-W on the Chief does nothing while
   the window holds anything else (home-chief-pane.md H2); Close Workspace on Home is refused (H3).

A tool beside the Chief in Home closes as a tab and leaves the Chief shown; only a press on Home
with nothing else in the window closes the window. A run naming its object (a context menu, `cmux
tab close --tab`, a caller-relative CLI run) closes that object and never the window.

## Cases

| # | Case | Before | After | Wrong since |
|---|------|--------|-------|-------------|
| 1 | Window with only Chief, Cmd-W | nothing (`TabKeyboardClose.ignore`) | window closes | efabde18a3ca, lawrencecchen, 2026-10-19 (Home Chief pane cannot close) |
| 1 | Window with only Chief, Shift-Cmd-W | refused, "Home can't be closed" | window closes | ca36eaa3dbc3, Lawrence Chen, 2026-10-06 (Home never closed by Close Workspace) |
| 1 | Chief plus another workspace, either key | nothing / refused | same (H2, H3) | n/a |
| 2 | Last tab of the window's last workspace, Cmd-W | workspace closes, window stays on Home | window closes | c42536a4bab2, Austin Wang, 2026-10-29 (each window gets its own Home, #27880: a window never empties, so the empty-window rule never fires) |
| 2 | Last workspace, Shift-Cmd-W | workspace closes, window stays on Home | window closes | c42536a4bab2 (as above) |
| 2 | Empty workspace (new-workspace actions), Cmd-W, nothing else | refused (no pane) | window closes | c42536a4bab2 (as above) |
| 3 | Window with only a browser tab or an agent chat | as case 2 | window closes | as case 2 |
| 3 | Settings window, DevTools window, Quick Look, any tool window | window closes | same (`WindowKeyTable`) | n/a |
| 3 | A top page over a window holding only Chief | refused ("This page has no tabs.") | window closes | ca36eaa3dbc3 (top page refuses) |
| 4 | Chief panel (Cmd-I) has the keys, Cmd-W | closes the tab under the panel | panel hides | 23f42b1dccb6, lawrencecchen, 2026-11-06 (Chief panel) |
| 5 | Palette, popup window, sheet or blocking dialog open | they take the key (`KeyRouter` steps 0, palette `closeItem`) | same | n/a |
| 5 | Find bar or a menu open | Cmd-W closes the tab, as in Chrome (Close Tab is a system-tier key) | same; default kept, not changed here | n/a |
| 6 | DevTools window key | closes DevTools (tool window) | same | n/a |
| 7 | Pinned tab | closes like any tab (cmux-ad i8, Chrome) | same; a lone pinned tab is a last tab (case 2) | n/a |
| 8 | Running program or unsent draft in the last tab | n/a (the window stayed) | window closes, terminal and draft kept in the closed window; Shift-Cmd-T brings them back | n/a |
| 8 | Running program in one of several tabs | its question | same | n/a |
| 9 | Last window closed | app keeps running; Dock click reopens the last closed window (with its Chief) | same | n/a |
| 10 | Full-screen window, other display, hidden Space | window closes as its close button does (`closeFromCloseKey`) | same path | n/a |
| 11 | `cmux action run closeTab` / `closeWorkspace` with no target | handler | same rule (the active window) | n/a |
| 11 | CLI or MCP naming the tab or workspace | closes it | same, never the window | n/a |
| + | Cmd-T then Cmd-W at once (creation on its way) | the creation is cancelled | same (`settling`) | n/a |
| + | Cmd-W while the last close still asks the daemon | the next tab closes (TabCloseGuard) | same (`settling`) | n/a |
| + | Option-Cmd-W (Close Other Tabs) | closes the others, never the window | same | n/a |

Tests: `cmux-tui/crates/cmux-window-rules/src/close_key_tests.rs` (the table above, row by row),
`cmux-layout-reducer-ffi` `window_rules_ffi` (`close_key_closes_a_window_holding_only_its_chief`),
`CmuxNextAppTests/CloseKeysWindowTests` (the app's own actions against a same-tree daemon).

Until the app FFI pin carries `window_close_key`, the app runs the handler (rule 3), as before.
