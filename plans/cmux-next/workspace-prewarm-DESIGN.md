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

- A warm-up not shown within 30 s (`WorkspacePrewarmBudget.grace`) goes: its view is torn down, its attachments
  closed. One `DemandTimer` holds the next grace end; no polling.
- Past the view cap the oldest goes (first in, first out). A closed or moved workspace's view goes at the next show
  pass; a window closing lets everything go.
- Main thread: the pointer path is a lock write per row change; the intent hop is once per rest; the build and
  each content step run in budgeted background frame steps (`FrameBatchQueue`, `.background`).

## Measures

- `WorkspacePrewarmTests` (live window, large session): a rest mounts, the click swaps the same view in; the cap
  holds; a warning lets go; critical warms nothing; a sweep mounts nothing; the shown workspace is never warmed.
- Fleet: `debug.workspace_switch` kind `prewarmed` vs `cold` time to first frame, and footprint before, during and
  after the grace (scripts/cmux-next/bench_hover_preload.py's click phase measures the dwell-then-click path).

## Files

- `CmuxNextHibernation/WorkspacePrewarmBudget.swift`: the budget, neighbors and the warm-up ledger (pure).
- `CmuxNextHibernation/WorkspacePrewarmer.swift`: signals, intents, levers, grace, pressure (one per window, generic over the view).
- `CmuxNextApp/Windows/WindowController+Parking.swift`: the window's hooks (build, warm steps, attach ahead).
- `CmuxNextApp/Windows/WindowController.swift`, `+MultiView.swift`: the show and companions take a premounted view.
- `CmuxNextApp/PaneController+Neighbors.swift`: `warmAhead`; a strip rest warms its neighbors.
- `CmuxNextApp/TabContentCache.swift`: hidden attach ahead; a take shows it.
- `CmuxNextSidebar/Views/SidebarListView+HoverPrefetch.swift`: an arrow step reports the row it heads for through `onHoverWorkspace`; `workspaceListOrder`.
- `CmuxNextApp/Screens/ScreenBarController.swift`: screen tab hover.
