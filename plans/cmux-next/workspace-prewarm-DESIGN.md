# Workspace warm-up: show real content in the first frame of a switch

Ask (Aziz 2026-12-01): pull every lever to warm a workspace, pane tab or screen the person is about to open, so its
visible tabs show content without flicker or wait, across every tabbing primitive, without overwhelming memory.

## Before

| Switch | What the show did |
| --- | --- |
| Sidebar row never shown in this window (or past the 32 parked) | Built the workspace view on the click (`kind=cold`): tree, panes, strips, then one terminal surface per frame, each attaching and replaying after its surface came: stand-ins and blank frames first. |
| Sidebar row parked, its terminal surface evicted by the warm set LRU | Swapped the view in, then a cold surface plus a replay. |
| Pane tab | A 100 ms rest made a never-made tab's content (`loadOnHover`); its neighbors nothing. |
| Screen tab | Nothing ahead. |
| Arrow-key step in the sidebar | Only the agent chat read-ahead. |

Browser pages already had hover wake (`browser.wakeTabsOnHover`, off by default since #37124 because restores made
the cold click slower); this change leaves pages' hibernation policy as it is.

## Rule

Signals become intents only after the hover dwell (`HoverWakeGate`, 100 ms, off the main thread): a sweep or a held
arrow key starts nothing. Each intent pulls the levers below, cheapest first, inside `WorkspacePrewarmBudget`.

| Signal | Levers |
| --- | --- |
| Pointer rests on a sidebar row; an arrow step heads for a row | Mount ahead (the view built in an idle frame step, laid out off screen, parked); content ahead for its shown tabs (one step each, viewport panes first); its sidebar neighbors (±1) attach ahead. A parked row only gets content ahead. |
| Pointer rests on a pane tab | Content ahead (as before); the tabs beside it attach ahead. |
| Pointer rests on a screen tab | That screen's shown terminals attach ahead. |

### More signals (Aziz 2026-12-02: "pull as many levers as you can")

Each is gated by a dwell or an intentional act, so a run of keys or a sweep starts nothing; all but the step's
direction of travel only attach ahead:

| Signal | Lever | Gate |
| --- | --- | --- |
| A workspace shows and stays shown (Next/Previous Workspace, Cmd-digit, a click) | Its sidebar neighbors (±radius) attach ahead: the next step of a keyboard run lands on replayed terminals. | `shownGate`, the dwell: a held Next Workspace key attaches nothing until it stops. |
| The shown workspace came from the row right beside it (a Next or Previous Workspace step, a click on the next row) and stays | The row one further the same way gets a rest's whole intent (`stepAhead`): a premounted view and its content, so the next step shows a built view instead of panes that fill in one by one (measured on 4-pane workspaces: the cold step shows 1 to 3 blank panes for 1 to 2 frames). | `shownGate`, the dwell; the view cap, the accuracy brake (a run that stops is one miss) and the grace, like a row rest. |
| A strip tab shows in the focused pane and stays (Ctrl-Tab, Select Tab N, a click) | The tabs beside it attach ahead. | `selectGate`, the dwell. |
| Command or Control held on purpose (the digit chips show) | The workspaces the Cmd-digits select attach their first shown terminal ahead, then the strip tabs the digits select. | The chips' own 0.3 s intentional hold; once per hold. |
| The pointer rests on a tab row in the sidebar | That tab's terminal attaches ahead (beside the agent chat's read-ahead). | `sidebarTabGate`, the dwell. |
| A terminal tab not on screen asks for attention (a finished turn, a question) | It attaches ahead: its banner, dot or row is the likely next click. | One per notification that posts; at most 4 held for attention (oldest goes), a tab with a surface is refused; a tab whose attention attachment went unopened through its grace attaches for attention again only after 5 minutes (a busy agent's tab is not replayed every 30 s). |

- **Attach ahead**: a hidden daemon attachment (socket and replay, no surface), taken by the surface when it comes
  (`TerminalAttachAhead`, 16 at most app-wide). Hidden: a failed attach waits for an event, never retries.
- **Content ahead**: `PaneController.warmAhead`: a terminal surface goes into the warm set's one LRU
  (`WarmSetBudget`, 8 to 24), so it never grows that set; a page or chat view only when it was never made. A
  hibernated page is left to the browser hibernation policy.
- **Mount ahead**: the same build and off-screen mount as the next Cmd-N's view (`WorkspaceSpareSlot`); the show
  takes it (`WindowController.show`, `debug.workspace_switch` kind `prewarmed`). Multi-view companions take it too.

## Memory

| State | Premounted views | Contents per intent | Neighbor radius | Attaches per intent |
| --- | --- | --- | --- | --- |
| Normal, 16 GiB or more | 2 | 4 | 1 | 6 |
| Normal, under 16 GiB | 1 | 4 | 1 | 6 |
| Low Power Mode | 1 | 2 | 0 | 2 |
| Pressure warning | 0 (all go at once) | 1 | 0 | 2 |
| Pressure critical | 0 | 0 | 0 | 0 |

- The app's own brake, read per intent (one `task_info`): an app footprint past a quarter of physical memory gets the
  warning row (no premounted view), past a third nothing; a serious thermal state the Low Power row, critical nothing.
  The system's pressure level comes late on a Mac with free memory while this app alone grows.
- Each intent's attachments stop at its cap as they start (`WorkspacePrewarmer.attachAhead(_:limit:)`). Before
  2026-12-02 the window attached every shown terminal of a workspace and only then cut the list it reported to the
  cap, so a workspace of many panes started more attachments than its row allowed.
- Accuracy (`WorkspacePrewarmAccuracy`): each rest's guess ends as a hit (its workspace showed within the grace) or a
  miss. After 6 misses in a row (reading the sidebar, hovering for hover cards) rests stop premounting views, the costly
  lever, and keep the cheap ones; the next hit turns mounts back on, and the rests before it (the scan that led to it) never count as misses.
- A warm-up not shown within 30 s (`WorkspacePrewarmBudget.grace`) goes: its view is torn down, its attachments
  closed. One `DemandTimer` holds the next grace end; no polling.
- Past the view cap the oldest goes (first in, first out). A closed or moved workspace's view goes at the next show
  pass; a window closing lets everything go.
- Main thread: the pointer path is a lock write per row change; the intent hop is once per rest; the build and
  each content step run in budgeted background frame steps (`FrameBatchQueue`, `.background`).

## Measures

- `WorkspacePrewarmSignalsTests` (live window): a key run attaches nothing until it rests, then once; a hold warms
  once per hold; attention and sidebar tab rows attach, a tab with a surface never; misses turn mounts off, a hit back
  on; footprint and heat shrink the budget. `debug.workspace_prewarm` reads each window's intents by cause, views,
  misses, budget and the terminals attached ahead.
- `WorkspacePrewarmTests` (live window, large session): a rest mounts, the click swaps the same view in; the cap
  holds; a warning lets go; critical warms nothing; a sweep mounts nothing; the shown workspace is never warmed.
- Fleet: `debug.workspace_switch` kind `prewarmed` vs `cold` time to first frame, and footprint before, during and
  after the grace (scripts/cmux-next/bench_hover_preload.py's click phase measures the dwell-then-click path).

## Files

- `CmuxNextHibernation/WorkspacePrewarmBudget.swift`: the budget, its footprint and heat limits, neighbors and the warm-up ledger (pure).
- `CmuxNextHibernation/WorkspacePrewarmAccuracy.swift`: hits and misses; mounts off while the guesses miss (pure).
- `CmuxNextHibernation/WorkspacePrewarmer.swift`: signals, intents, levers, grace, pressure (one per window, generic over the view).
- `CmuxNextApp/Windows/WindowController+Parking.swift`: the window's hooks (build, warm steps, attach ahead).
- `CmuxNextApp/Windows/WindowController.swift`, `+MultiView.swift`: the show and companions take a premounted view.
- `CmuxNextApp/PaneController+Neighbors.swift`: `warmAhead`; a strip rest warms its neighbors.
- `CmuxNextApp/TabContentCache.swift`: hidden attach ahead; a take shows it.
- `CmuxNextSidebar/Views/SidebarListView+HoverPrefetch.swift`: an arrow step reports the row it heads for through `onHoverWorkspace`; `workspaceListOrder`.
- `CmuxNextApp/Screens/ScreenBarController.swift`: screen tab hover.
- `CmuxNextApp/Focus/WindowShortcutHints.swift`: a hold's digit targets. `CmuxNextApp/SidebarBridge.swift`: sidebar tab rows.
  `CmuxNextApp/Notifications/NotificationCenterService.swift`: attention. `CmuxNextApp/Control/DebugHibernationControl.swift`: the readout.
