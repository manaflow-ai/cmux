# Workspaces list: drag to reorder

A person reorders the iPhone's Workspaces list by dragging a row, as they drag a row in the Mac's
sidebar. The row lands where it was dropped at once; the Mac's answer settles it quietly. Afterwards
the phone's order and the Mac sidebar's order are the same, row for row.

## One ordering model

The Mac's sidebar document (`sidebar.get`, capability `sidebar-doc-v1`) is the order. The drop is
planned by the Mac's own reducer, the one its sidebar drag runs
(`cmux_layout_reducer::sidebar_doc`, through `cmux-mobile-workspaces-list` `row_drop`), and sent as
the one change the Mac sends for a drag: `sidebar.apply {ops}`.

1. **Lift.** A long press on a row shows its menu as before; moving the finger lifts the row (UIKit's
   menu-to-drag hand-off, as in Files and Reminders). The list loads every page of that Mac's rows
   first, so any place can be reached, and from then on holds every structure change from the Macs
   until the drop: no row jumps under the finger.
2. **Aim.** The rows stay still and a line marks the gap under the finger, as on the Mac; the list
   scrolls at its edges. The gap is the finger's place among the rows (the first row whose middle is
   below it), not UIKit's insert placeholder: on a device that placeholder slid the dragged row's own
   cell back under the finger, and its destination flipped between the gap and the row's own place,
   so drops landed nowhere or a few rows off. A line only shows where the row may land (the same
   Mac, the same tier: below). Inside a group its header is highlighted, and on a header's middle the
   header itself is (into the group). Moving the finger up into the open menu picks a menu item, as
   everywhere in iOS: move the row while it lifts, or down or sideways once the menu shows.
3. **Drop.** The phone turns the gap into its neighbours (the row above, the row below, and whether
   the drop is inside a group) and asks Rust for the plan. Rust loads the document held, replays the
   phone's drops still in flight, resolves the target, plans the ops with the reducer (`plan` `Drop`,
   which handles archived groups and the pinned side of a group) and applies them: the reply is the
   ops and the document as it will be.
4. **Shown at once.** The list moves the row into the gap in the same frame (the cell drops into the
   gap), the store takes the new places synchronously, and the predicted document is drawn through the
   same code that draws a document from the Mac (`ArrangementReads.arrangement` and
   `WorkspaceProjection.rearrange`). Until it is drawn, the list holds any model that does not have the
   row where it was dropped.
5. **Settled.** The phone keeps the drop pending, and every document that arrives from the Mac in the
   meantime is drawn with the pending drops replayed on top: a Mac change that lands first never pulls
   the row back. When `sidebar.apply` answers, the phone reads the document and drops the pending
   drop; the Mac's order is the order drawn, and it is the one predicted, so nothing moves. If the Mac
   placed it elsewhere (its document changed meanwhile), the row slides to the Mac's place.
6. **Refused.** A refusal, a timeout or a lost link drops the pending drop; the row slides back to
   where it was (animated, one move, no flash) and the list says why in its toast.

A Mac without the sidebar document (an older cmux) keeps the commands it has: a drop within one
container (the loose rows, one group, or Pinned) is `arranger.place` next to its neighbour, as
Move Workspace Above/Below; a drop that changes container is refused there.

## Edge cases

Each row is a case, what the phone does, and the test that proves it. "Plan" tests are Rust
(`cmux-mobile-workspaces-list` `row_drop_tests.rs`, run on the Mac's reducer and checked against
the Mac's view order); "Model" tests are Swift (`WorkspaceDragReorderTests`: the store, the backend
and the toast); "List" tests are Swift (`WorkspacesDragSettleTests`: the collection view's hold and
settle); "Dogfood" is a recorded drag on a paired simulator with the Mac sidebar read back after it.

| # | Case | Behaviour | Test |
|---|---|---|---|
| 1 | Top to bottom of a Mac's rows (scrolling) | Autoscroll at the bottom edge; drop after the last row: last at the top level. | Plan `top_to_bottom`; Model `topToBottomShowsAtOnceAndReachesTheMac`; Dogfood |
| 2 | Bottom to top (scrolling) | Autoscroll at the top edge; drop before the first row: first at the top level. | Plan `bottom_to_top`; Dogfood |
| 3 | Gap between a group's last member and the next loose row, finger in the upper half of the gap | Into the group, after its last member. The group's header tints while this is the target. | Plan `boundary_upper_half_joins_group`; Model `boundaryIntoGroupAndOut`; Dogfood |
| 4 | The same gap, lower half | Out of the group, before the loose row. The gap runs from the last member's middle to the next row's middle (a header's: the top of its "into" band), split at its middle, so leaving gets as much room as joining. | Plan `boundary_lower_half_leaves_group`; Model `boundaryIntoGroupAndOut`; Dogfood |
| 5 | Gap right under an open group's header | First in the group (after its pinned members: the reducer keeps pinned members first). | Plan `under_header_is_first_member`, `under_header_after_pinned_members` |
| 6 | Onto the middle of a group header (open or collapsed) | Into the group, at its end (the Mac's header "into" band, 25–75% of its height). | Plan `into_header_appends`; List `aDropIntoAFoldedGroupIsShownByItsAbsence`; Dogfood |
| 7 | Gap under a collapsed group's header | After the group, at the top level (its members are not on screen, so the gap is after the group). | Plan `under_collapsed_header_is_after_group` |
| 8 | Into an empty group (its header, or the gap under it) | Its only member. | Plan `into_empty_group` |
| 9 | Out of a group, last member leaves | The group stays, empty, where it was (the Mac keeps empty groups). | Plan `last_member_leaves_group_stays` |
| 10 | Between two groups | Gap between group A's last member and group B's header: upper half into A, lower half before B at the top level. | Plan `between_groups` |
| 11 | Within one group | Reorders the group. | Plan `within_group` |
| 12 | Into an archived group | Joins it and the group stays archived (the reducer's drop plan, as the Mac's drag). | Plan `into_archived_group_stays_archived` |
| 13 | Pinned row within Pinned | Only the Pinned band's own rows show and drag there (top-level pinned workspaces, the Mac's Pinned section); they reorder the band. A pinned group's members show under their group, not as Pinned rows (before #87063 they listed in Pinned and a drop next to one was refused: "Couldn't move"). | Plan `pinned_reorder`; Model `noDragWhereTheMacTakesNoMoves`; Dogfood |
| 14 | Pinned row to the Workspaces part, or a loose row into Pinned | Not offered: a drag never pins or unpins (the Mac's rule); the gap never crosses the Pinned boundary: past it the line stays at the near end of the row's own part (pair dogfood: a pinned row dragged into Workspaces drops back at the end of Pinned). Pin and Unpin stay menu actions. | Plan `a_drag_never_pins_or_unpins`; Dogfood |
| 15 | Member pinned inside its group | Moves among the group's pinned members; an unpinned row dropped above them lands right under them (the reducer's pinned side). Out of its group it leaves its pin behind, as on the Mac. | Plan `pinned_member_side` |
| 16 | Row of Mac A to Mac B's rows | Not offered: the gap only opens among the dragged row's Mac; the plan refuses it too (`cross_machine`). | Plan `another_machines_rows_refuse` |
| 17 | Single row in the list | Lifts and drops back; nothing is sent. | Plan `single_row_unchanged` |
| 18 | Drop at the same spot | No line shows (not one across the row's own empty cell); nothing is sent; nothing moves. At its own place a group's last member can still leave the group (lower half: the line at its cell's bottom edge) and a loose row under a group can join it (upper half: the indented line at its top edge); that drop is sent. | Plan `same_spot_unchanged`, `own_place_changes_group`; Model `dropInPlaceSendsNothing`; List `theGapFollowsTheFingerNotThePlaceholder` (line) |
| 19 | Rows not loaded yet (paging, 100 per page) | Lift loads every page of the Macs' rows once, then holds; the whole list is reachable. Paging resumes after the drop. | Dogfood (a long list) |
| 20 | Search or filter active | No drag: the rows shown are not neighbours in the Mac's order. Long press shows the menu only. | Dogfood (`WorkspacesList.canDragRow`) |
| 21 | Group by Folder | No drag (the folders are this phone's view, not the Mac's order). | Dogfood (`WorkspacesList.canDragRow`) |
| 22 | Needs You rows | No drag: Needs You is sorted by status, not the Mac's order. | Dogfood (`WorkspacesList.canDragRow`) |
| 23 | Mac offline, or link lost mid-drag | Lift is offered only while the row can be arranged (`canArrange`). A link lost mid-drag: the drop shows at once, the send fails, the row slides back with "Couldn't move …". | Model `refusalPutsTheRowBackAndSaysWhy`; List `aRefusalSlidesTheRowBack` |
| 24 | Mac refuses (or answers late) | Pending drop dropped; row slides back once, animated; toast. Past 4 s with no model showing the drop, the list shows the Mac's order. | Model `refusalPutsTheRowBackAndSaysWhy`; List `aRefusalSlidesTheRowBack`, `pastTheLimitTheMacsOrderShows` |
| 25 | Mac reorders other rows during the drag | Held until the drop; then shown with the drop on top. | List `aMacReorderMidDragWaitsForTheDrop` |
| 26 | Mac changes the document before the drop is answered | Drawn with the pending drop replayed on top: the dropped row stays. | Plan `pending_replayed_over_mac_change`; List `theDroppedRowStaysUntilAModelShowsIt` |
| 27 | Rapid successive drops before confirmations | Each drop plans on the document with the earlier ones replayed; each settles on its own; a refusal of one keeps the others. | Plan `two_pending_drops`; Model `rapidDropsEachSettleOnTheirOwn` |
| 28 | Workspace added during the drag | Held until the drop, then shown. | List `aMacReorderMidDragWaitsForTheDrop`, `theDroppedRowStaysUntilAModelShowsIt` |
| 29 | The dragged workspace closed on the Mac during the drag | The plan refuses (`unknown_item`); a pending drop whose row is gone is dropped; the list catches up. | Plan `dragged_row_gone_is_refused`, `a_pending_drop_whose_row_is_gone_is_dropped` |
| 30 | A neighbour of the gap closed during the drag | The drop resolves against the document: a gap whose neighbour is gone uses the other neighbour; none left, nothing is sent. | Plan `vanished_neighbour` |
| 31 | Rename during the drag | Held with the order; shown when the drag ends. | List `aMacReorderMidDragWaitsForTheDrop` |
| 32 | Home | Not draggable and never a neighbour (`canDrag` refuses Home). | Model `noDragWhereTheMacTakesNoMoves` |
| 33 | A row still being created | Not draggable (no Mac place yet). | Dogfood (`WorkspacesList.canDragRow`) |
| 34 | VoiceOver | The row's Move Workspace Above/Below actions stay; drag is the sighted path. | — |
| 35 | A Mac without the sidebar document | The phone arranges its own store and sends the Move commands it has (`aDocumentMacShowsTheDropItself` covers the document path). | Model `aDocumentMacShowsTheDropItself`, `gapsNameTheMacsPlaces` |
| 36 | Any gap the Mac's rules refuse (over a pinned group's header, which is the Pinned band's top level; a pin into an archived group) | Asked of the Mac's own plan once per gap while dragging (`refusesDrop`): no line, the drop is forbidden and sends nothing, as the Mac's drag, instead of a "Couldn't move" after the drop. A refusal that still comes (the Mac changed meanwhile) says why in the row's terms. | Plan `a_drag_never_pins_or_unpins`, `over_a_pinned_group_is_the_pinned_band`; Dogfood |
| 37 | A fast drag, or the list autoscrolling under a still finger | The line follows the finger every display frame (UIKit asks for the drop target less often). | Dogfood |

## Order after the drop

`row_drop_tests.rs` checks each plan case by applying the ops with the reducer and reading the Mac's
own view order (`sidebar_doc::view`) back, and the UI tests read the Mac's order from the paired
Mac's sidebar after each move (dev build report).
