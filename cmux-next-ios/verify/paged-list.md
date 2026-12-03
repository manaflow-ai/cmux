# PagedList: the one infinite-scroll list

`CmuxMobileDesign/PagedList/` holds the iPhone app's shared paginated list. It loads pages as the
reader scrolls down (`.down`: Feed, chat lists, workspaces) or up (`.up`: a chat's history, opened at
its newest row at the bottom). The UI tests are `UITests/PagedListUITests.swift`, and the DEBUG lab
is `-cmux-mobile-paged-lab DIRECTION:SCENARIO` (`CmuxMobileShell/PagedListLabRoot.swift`).

## What it guarantees

| Guarantee | How | Proof |
|---|---|---|
| A page that lands never moves the row being read | The anchor (first row under the reader's top; for an `.up` list at its newest end, the lowest row's bottom, so a change above pushes the older rows up as in Messages) is captured before the snapshot apply and restored after the layout pass that placed it | `test{Down,Up}PageLandsWithoutMovingTheReader*`: row frame from outside, ≤ 0.5 pt, plus the lab probe |
| A row above the reader that changes height moves nothing | `PagedListLayout` sets `contentOffsetAdjustment` for every self-sizing change of a row that starts above the reader's top. Without it, UIKit's list jumps when you scroll up into rows that had estimated heights | Same tests at the accessibility text size (heights far from the estimate) |
| A layout pass mid-scroll moves nothing | While a finger or a fling moves the list away from its newest end, each layout pass keeps the row under the reader's top edge where it was drawn when the pass started (a row above that changed out of view, a window move); between passes the scroll moves it. A `.down` list's slide to new rows at its top holds them the same way (the rows it reveals size themselves as they come into view). An update that only changes rows' values (an edit that grows a row) mid-scroll or mid-slide keeps the reader like one that adds or removes rows. At rest, every pass puts the reader back where the last one left it. A row cut by the reader's top edge counts as above the reader everywhere (the layout's correction, the restore, each pass's hold and the frame-shift measure): when it changes height, at rest or mid-scroll, the rows below it stay put. An update keeps the row being read at the last pass first, even when a fling carried it a few points past the top edge. | `testWindowedHugeListKeepsMemoryBounded` and the stress bench (`frameShift` ≤ 0.5 pt while scrolling under load) |
| No re-measure flicker | Heights are cached per row value, width and text size. A row that comes back into view takes its height without a SwiftUI sizing pass | Fling tests (frames and hitches in `PAGEDLIST` lines) |
| No blank edge on a fling | The next page is asked for 2 screens before the edge (`UIScrollView.pagedScreensToEdge`), on every scroll step and after every update | `test*FlingsMeetRowsWithoutHitches`: >90 rows read during flings |
| `.up` opens at, and stays on, the newest row | Each layout pass of a following list re-pins to the bottom (keyboard, rotation, a sent row, a row that grew). A short list sits at the bottom (top inset). A reader in the middle keeps the bottom edge's distance when the height changes | `testUpStaysOnNewestThroughKeyboardAndSend`, `testUpLiveRowsKeepAReaderAboveInPlace` |
| Every state | First page: loading, failed (read again on its own, `AutoRetry`; past the quiet bound it says why, with no button), empty. Edge: more/loading (spinner), failed + Try Again, end (optional label). The spinner and the end are one height (52 pt); the failed state is taller (its message, then Try Again). An edge that changes state on screen moves no row being read: in an `.up` list read at its oldest end the edge grows upward, its Try Again stays in view | `testLoadingFirstPage`, `testFirstPageFailureRetriesOnItsOwn`, `testEmpty`, `testEdgeFailureThenTryAgain`, `testEndOfList`, `PagedListEdgeStateTests` |
| Bounded memory | Cells are reused (O(rows on screen) views). Row heights are kept per text size (three sizes) in an LRU table bounded by `heightCap(rows:)` (four times the rows held, at least 1000); a row that leaves keeps its height (and the value it was measured for) up to `absentHeightCap(rows:)` (as many as the rows held, at least 250), so a cleared filter measures nothing again ("Heights per text size"). With `memory: .window(N)` the model keeps about N row values in memory and the rest on disk ("Memory") | `testWindowedHugeListKeepsMemoryBounded`, `PagedListModelGuardTests` |
| No layout shift in any frame, under load | The per-frame shift measure ("Stress bench") fails a frame where the row being read moved for a reason other than the scroll | `PagedListStressUITests` (direction × speed × load), the `ios-pagedlist` bench |
| New rows at the newest end slide in (`.up`); a `.down` list stays at its top | A critically damped spring on the display link ("New rows at the newest end"); a `.down` list at rest at its top is put back there after the update (I8-7) | `testUpStaysOnNewestThroughKeyboardAndSend` (slide frames > 5), `testDownNewRowShowsAtTheTop`, `PagedListDownArrivalTests` |
| The rows ride a composer and the keyboard | `pagedBottomAccessory` pins any view to `keyboardLayoutGuide`; the list's bottom edge is its top ("Bottom edge", "Bottom accessory") | `testUpComposerRidesTheKeyboardMidList` |
| Pages are read once | "Paging guards" | `PagedListModelGuardTests` |
| Sections hold the reader too | A section, a section header or footer, or the list's header that comes, goes or resizes above the reader is kept like a row: the anchor, the restore and the shift measure place rows by their position in the list's flat order across sections ("Sections") | `PagedListSectionsTests`, the stress cases `STRESS-{down,up}-medium-sections` |

## Sections

`PagedList(direction:sections:...)` takes `[PagedListSection<Item>]`: each section has an id, its rows,
and an optional `header` and `footer` (text) plus `info` (anything a custom header draws from). The
`items:` init is one section with no header. Each section is a real collection view section, its header
and footer the list layout's supplementaries: they scroll with the rows (PagedList never pins them).

| Option | What it does |
|---|---|
| `.pagedAppearance(.insetGrouped, minRowHeight:)` | The system's grouped rows, as a SwiftUI `Form` or a Settings page: list cells (rounded groups, system separators, the grouped cell background and its tap highlight), the system's row margins and a 44 pt minimum height, grouped header and footer text. The screen draws `bgGrouped` behind the list. `.plain` (the default) keeps the app's own rows: edge to edge, separators drawn by the row |
| `.pagedSectionHeader { head in }` / `.pagedSectionFooter { head in }` | The screen's own views for headers and footers (default: the system's text for the list's look). A header is drawn again when its text or `info` changes; its height is kept like a row's |
| `.pagedHeader { }` / `.pagedFooter { }` | A view above every section (Home's pinned tiles, an intro) or below them. Drawn again on each update; a height change above the reader moves nothing they read |
| `.pagedHeader(id:) { }` / `.pagedFooter(id:) { }` | The same, with `id` saying what it draws (its input or a version): an update with the same `id` (a window move, a page) neither draws nor measures it again; its height is kept per `id`, width and text size (I9-4: Home's header measured 18 ms inside each window move) |
| `.pagedSectionSpacing(pt)` | The gap above each section but the first (Workspaces: 4 pt) |
| `.pagedOnSelect(selectable:) { item in }` | A tap selects a row (system highlight, then the action). `selectable` leaves out rows holding their own control (a Toggle, a Menu, a Picker). Rows get no environment from the screen, so a `NavigationLink` inside one doesn't push: push from the action with `navigationDestination(item:)` or a path |
| `.pagedSwipeActions(allowsFullSwipe:) { item in [...] }` | Trailing swipe in any section; `[]` for a row with none. `PagedListAction(isEnabled: false)` shows grey and does nothing; a disabled first action is never the full swipe's. Never a leading swipe (the team sidebar's) |
| `.pagedOnAwayChange { away in }` | The reader left (true) or came back to (false) the newest end, as `PagedListNewest.isAway` (with its hysteresis) |

A row that holds no data (a "Scan QR" row, "New Chat", "Take Snapshot", a title row) is an item like the
others: give the list an enum of row kinds and draw each in `row`. A section with no rows and a header or
footer still shows them, and a list of only such sections is not drawn as empty. Paging reads at the
list's ends: the older edge is below the last section of a `.down` list (above the first of an `.up` one),
so the section at that end is the one that grows. A row whose id moves to another section moves there (a
diffable move, unanimated; the reader kept).

The grouped look against the system's: `-cmux-mobile-paged-lab grouped:paged` and `grouped:form` draw one
Settings page both ways (`PagedListGroupedGallery`); `PagedListGalleryUITests` shoots both, light and dark.

### Sections and memory

A windowed model (`PagedListModel(..., memory: .window(N))`) holds about N rows wherever they are. A list
whose rows fall in sections (Workspaces: Needs You, Pinned, Recent) keeps its rows in one model, ordered
as they show, each row carrying its section, and builds the sections from the window:
`PagedList(model, sections: { PagedListSection.runs(of: $0, key: \.section, header: ...) }, row:)`. So the
cap holds across every section: Needs You and Pinned are rows like the others, held while they are in the
window, on disk when the reader is deep in Recent, and read back as the reader nears the top. Nothing is
"resident" outside the cap. A section split by the window's edge shows the part in memory, with the edge's
spinner at the side still reading. A screen that keeps a small section as its own array beside the model
(a few rows at most, which it can bound, such as recovery panels) passes it as another section; it is not
counted in the window and must stay bounded on its own.

Moves between sections at rest at the top, reorders held until a scroll ends, the row context menu,
heights per text size, updates held off screen and edit mode are in "Holding updates", "Heights per
text size" and "Context menu and edit mode" below.

## Bottom edge

The list's bottom edge is what covers its bottom: the home indicator, a tab bar, a composer, the
keyboard. When it moves, `PagedListBottomPinning` says what the rows do:

- `.ridesBottomEdge` (the `.up` default, Messages and Telegram): the rows move with the edge, so the
  row above the composer stays above it as the keyboard comes and goes. A reader at the newest row
  stays on it.
- `.keepsRows` (the `.down` default): the rows stay where they are on screen; the edge covers or
  uncovers the bottom.

`.pagedBottomPinning(_:)` overrides the default.

## Bottom accessory

`.pagedBottomAccessory(followsKeyboard:) { anyView }` pins any SwiftUI view under the rows (a composer,
a reply bar, a toolbar, a custom panel). The view's bottom rides `keyboardLayoutGuide`, so UIKit moves
it in the keyboard's own animation and with the finger in an interactive dismissal; the list's bottom
inset is the view's top, set in the same layout pass, and the rows answer it as the pinning says. The
view grows on its own (SwiftUI) animation inside a tall transparent host, and touches above it reach
the rows. `followsKeyboard: false` keeps it at the bottom (a toolbar that the keyboard covers). The
first page's states (loading, failed, empty) show over the rows so the accessory keeps its focus.
A screen with no accessory and no newest-rows indicator keeps the plain list (no host controller).
`.pagedBottomAccessory(background: .bar) { composer }` gives the view a background that reaches down
past the home indicator and behind the keyboard, so no row shows under or below the composer; without
`background:` the view draws its own (or none). The host ignores only the keyboard and the bottom
container safe area when an accessory is set, so the rows still stop under a navigation bar or banner.

## New rows at the newest end

A reader at the newest end sees rows that arrive slide in, as in Messages: an `.up` list keeps its
offset for the frame the row lands (it is under the composer), then `PagedListScrollSpring` slides the
offset to the new bottom. A `.down` list at rest at its top stays there: the new rows show at the
top and the ones read move down under them, as UIKit's table did (I8-7: holding the rows and sliding
left the list off its top for each arrival, UIKit's offset restore inside the update moved it by the
new rows' height first, and the list counted itself away from its newest row; with a row a second it
never got back). Mid-slide (the indicator's jump), a `.down` list keeps its rows and the slide goes on
to the new top. The spring is critically damped (no overshoot), its response is the theme's `smooth` motion
(0.35 s), it runs on a `CADisplayLink` at up to 120 Hz and places the offset for each frame's
`targetTimestamp`. The target is read every frame, so another arrival, a row that grows or the
keyboard mid-slide retarget it with no seam, and the spring starts each frame from where the list
is, so the list keeping its rows in place as another row lands is not undone. A finger resting on the
list (touching, not dragging) holds the slide where it is, and it carries on when the finger lifts;
rows that arrive under a resting finger stay out of view (the rows under it don't move) and slide in
when it lifts. A drag stops the slide, and rows held for the finger then count on the indicator; rows
that arrive while a drag or a fling is at the newest end land out of view, the list still counts as
at its newest end within their height, and when the scroll ends there it slides on to them. The
indicator's jump stops a fling first. The spring ends when the offset reaches its target, also when UIKit rounds
the offset to the pixel. Reduce Motion, or
`.pagedAnimatesNewest(false)`, jumps instead. A reader away from the newest end is not moved: the rows
land out of view and the newest-rows indicator counts them.

The indicator is the screen's own: `.pagedNewestIndicator { newest in ... }` draws from
`PagedListNewest` (`unseen`, `isAway` with hysteresis, `jump`). It sits at the newest end: above the
bottom edge of an `.up` list, under the top edge of a `.down` one, so it never covers the older edge's
spinner or Try Again. `PagedListNewestPill` is a ready-made one; no screen uses it yet.

## Memory

`PagedListModel(direction:source:memory: .window(N))` (rows that are `Codable`) holds every row's id in
order (`PagedListOrder`, a linked list: a change anywhere is O(1)) but only about N values, the rows
around the reader (at least 120). A quarter of them (`PagedListMemory.readAhead(window:)`, 50 of 200)
are the rows just past the end of the rows shown that the reader heads to, read back from disk ahead of
the reader, off the main thread, and held unshown; the list shows the rest (150 of 200), the reader in
their middle. When the reader is as far from that middle as the rows read ahead reach, the rows shown
move by that much (50 rows), taking the rows read ahead from memory: the rows that leave and the rows
that come land in one update, with no disk read and no second update between, once per 50 rows read
(I9-4; it was two updates per 50, the trim and then the rows read back). Under a `PagedList(model)` the
list sizes the rows read ahead into its height cache once they land, in each frame's spare time only (after
the frame's layout is committed, up to 1 ms before its deadline and at most 4 ms, nothing in the frame after a
late one), a list that can't size rows ahead (no height cache, grouped or editable rows) gives the model no
sizing to wait for, and a move that is due waits until they are all sized, so its update lays them out at known heights
with no SwiftUI sizing inside it; a reader within a quarter of the read-ahead of the window's end (12 rows
of 200, counted from the screen's leading row) moves it at once, sized or not, and a move never shifts by
more than the rows read ahead. The list reports how many rows are on screen, and the window keeps the
screen in its middle. A screen that shows more rows than the window's middle leaves can't stray far
enough on its own, so the list's ask at the window's end (`loadMore`, `loadNewer`) moves the window then.
A turn takes 12 rows back, so a row of jitter keeps the rows read ahead. At most N values are in memory,
the rows read ahead included. Values that leave go to the list's spill file (`PagedListSpill`, one append-only
file in Caches, an index in memory, one serial queue off the main thread), or stay as read-ahead rows
when the reader turns back toward them. The list shows the contiguous run in memory and an edge (spinner) at a side still
reading from disk, the same edge a page read shows. All lists' files share a 1 GB cap
(`PagedListSpillBudget`); past it a row stays in memory, so nothing is lost. Files go with their model,
and an earlier launch's files are deleted when the first windowed list is made. A live arrival beyond
the window counts toward the indicator's `unseen`; the jump brings the newest rows back first.

The window's own guards:

- The window follows the row being read, which it keeps in its middle; reaching the window's end reads
  ahead on that side and moves nothing more (with no reader reported, the end is taken as the reader).
  Asking again, before or after the rows are back, moves nothing, and no move starts while the window
  waits on a disk read, so the window never passes the reader. A scroll faster than the read-ahead
  (more than the rows read ahead between two reported rows) reads the rest from disk as before:
  that side's edge spins until they land.
- Nothing the model publishes is set again unchanged: a call that changes nothing the list shows (a read
  ahead landing, an edit to a row out of the window) costs the screen no update.
- A row changed while its disk read runs keeps the change: the read's older value is dropped and the
  row read again. A list read again from its first page drops every older read's answer.
- A row the disk cannot give back (a failed read, a damaged record) is dropped from the list once
  (`lostRows`), not asked for forever.
- Rows read back from disk at the newer edge are not new rows: they don't count on the newest-rows
  indicator, and the list does not follow them (only a list that holds its newest row follows it).

Why disk and not only dropping values to refetch them: a live list's rows (edits, inserts, moves) are
not what the server pages return any more, so a refetch would lose changes. SQLite would add a schema
and a dependency for what is an id → bytes map read in order.

## Paging guards

Pagination bugs are mostly duplicate work; the model owns every guard so a screen cannot get them wrong:

- one first-page read at a time: a second refresh waits for the first instead of reading again;
- a refresh drops the answers it replaced (a generation token), including an older page in flight;
- one older read at a time (the edge is `.loading` while it runs);
- a cursor the source already gave stops the edge (it would read the same page forever), and so do
  8 empty pages in a row (`stoppedLoops` counts both);
- ids are de-duplicated within a page, against rows already read, and in live arrivals;
- a first page read again merges into the rows read so far (`mergeHead`): the older pages and the
  reader in them stay, and nothing is read twice.

### A first page on hand

A source whose rows are already on the phone (a store's drafts, the app's workspaces, a call's
captions, kept rows) returns them from `PagedListSource.firstPageNow()`. The model's source inits
read it once: the model starts `.loaded` with that page, its cursor and edge, before any task runs, so
the list's first layout pass draws the rows (or the empty state) and a sheet sliding up never shows
"Loading…". The screen's `.task { await model.loadFirst() }` still reads the first page, over the rows
shown, as a refresh does. A windowed model keeps only its window of the page in memory, as with any
page. A source that reads over the network leaves it nil (the default) and keeps the async first
page. Tests: `PagedListFirstPageTests`.

## Scrolling from the screen

`PagedListControl<ID>` (one per list, `@State`, attached with `.pagedControl(_:)`) lets a screen move
its list: `scrollTo(id, at: .top | .center | .visible, animated:, completion:)` and read
`visibleBottom` and `frame(of:)` (both measured from the top of the list's bounds, which sits under
the bars: the visible area starts at the list's top content inset, so a row under the bars can have a
positive `minY`). The completion runs once with
`.arrived`, `.interrupted` (a finger, the status bar's scroll to top, the newest-rows jump, another
scroll; a scroll asked while a finger is on the list, the newest-rows slide runs, or from the completion
of a scroll a finger or the jump interrupted is refused this way, as is a jump that rows sizing on the
way kept from reaching the row) or `.notHeld` (the list doesn't show
that row, or was released mid-scroll). `scrollTo` never
loads a row and never retries: on `.notHeld` the screen brings the row in first (a windowed model's
reader) and calls `scrollTo` again once the list shows it.
An animated scroll rides a spring whose target is read each frame, so rows that land or size themselves on the way retarget it; Reduce Motion makes it a jump. The move is the list's own:
the shift measure counts it as explained, and the place it ends at is kept.

## Holding updates

- **Off screen.** A list with a screen pushed over it is never diffed (only a text size change or
  edit mode turning on or off lays it out again, to size its rows): the latest update
  waits and applies as it comes back, before the first frame it draws.
- **Reorders while scrolling** (`.pagedHoldsReorders()`): an update that shows the same rows in another
  order or other sections (a row into or out of Needs You, a pin) waits while a finger or a fling moves
  the list; the rows' values and the headers update in place. It lands in one pass when the list rests
  (the scroll's end callbacks, or a 0.1 s rest check for a scroll that ends with none). At rest at the
  top the rows slide to their places (none with Reduce Motion); below it the row being read stays put.
  Rows that arrive only above the reader while the list moves (the sections the same, rows that leave
  out of view: a busy Mac's row from a page not read yet moving to the top of Recent) wait with the
  order and land at rest the same way, as the old Workspaces list, which held every row, held them.
  Rows that arrive at or below the reader, and arrivals at rest, apply at once.
- **Live values.** An update that changes only rows' values (no row comes, leaves or moves, no header,
  footer or edge changes) draws the changed rows in place, in the cells on screen and the ones the
  collection view prepared ahead: no snapshot, no diff, no layout pass and no reader anchor for it (a
  cell it misses takes the new value as it shows), and the
  reader stays put. A changed row on screen whose new value draws at another height (read from the
  height cache, else measured) takes the snapshot path instead, in every state (at rest, under a finger or
  a fling, mid-slide): the row sizes inside that update, which keeps the reader with its anchor. Left to
  UIKit's own self-sizing, the size landed outside any pass and moved the rows read. An `.up` list on its
  newest row under a finger, a fling or its slide takes the snapshot path too, which keeps its newest
  row's bottom.
  A `reconfigureItems` snapshot per value made a busy Mac's Workspaces list re-solve its layout and put
  the reader back on every tick (`PagedListLiveValuesTests`).
- **Rows that come or go out of view.** An update where rows arrive or leave, any number of them, every
  one above the reader's top edge or below the viewport, and no other row moves or changes section (a busy
  Mac's row from a page not read yet moving to the top, a windowed model's move: a hundred rows dropped
  above the reader and a hundred read back below), edits the shown snapshot: those rows inserted or
  deleted (a run of new rows in one insert), nothing rebuilt or diffed. A paging edge that appears, leaves
  or changes state out of view goes with them (the spinner of a window that left the newest rows). The
  update's own pass keeps the row being read (its offset set from the layout's frame for that row after
  the edit, before the pass), so no restore pass follows it; one that misses puts the row back and counts
  as a restore. A row or an edge in view, a new section, or rows arriving at a followed newest end take
  the full path: the whole snapshot and the reader's anchor. The full path cost 11.6 ms an update under
  the Workspaces rig's scroll (ws-500-live8, 113 of them in 22 s), and each window move took it twice
  (`PagedListMembershipTests`; tests count `fullApplies`, `membershipApplies`, `restores`).
- **A scroll from code** (a screen's, VoiceOver's, an auto-scroller's, the list rig's): an offset move no one
  in the list made (no finger, fling, correction, slide or layout of its own) counts as the reader scrolling
  for 0.1 s, so reorders wait as under a finger and the rest check lands them, and it decides whether the
  list follows its newest row as a finger's scroll does: only a move at rest with the list's size and
  insets as its last pass left them, no slide, seek or owed correction (UIKit's own move for a keyboard,
  an inset or a frame never ends following; `PagedListFollowGeometryTests`). The same move reports the
  row being read (`onReading`), so a windowed model moves its window with a VoiceOver or code scroll
  (`PagedListCodeScrollWindowTests`: 2,000 rows read to the end from code, never more than the window held) (the list it replaced did the
  same; listperf otherwise measured every live reorder landing mid-scroll).

## Heights per text size

Each row's measured height is kept per text size (the cell's own trait), for the value and width it was
measured at: a text size change and back measures nothing again. The three sizes shown last are kept.
A row the list stops showing keeps its height, so a search or filter that is cleared measures no row
again. Such a row's entry keeps the value it was measured for, so rows the list no longer holds are
capped separately at `absentHeightCap(rows:)` (as many as it holds, at least 250) per size: a windowed
model's spilled values are not kept in memory here beyond that. Each size has a full-width table and an edit-mode one, each bounded
by `heightCap(rows:)` (four times the rows held, at least 1000); the heights used longest ago go first.
A row showing its delete control (edit mode) is narrower: its height is kept apart from the full-width
one, and entering or leaving edit mode sizes rows again with the reader kept in place.

**Heights by shape.** `.pagedHeightShape { item, textSize in AnyHashable? }` names a row's shape: rows the
closure gives the same non-nil value draw at the same height at a width and text size (the Workspaces
list's rows: icon kind, one line or two). The first row of a shape is measured; a row the list never
showed takes that height at the same exact width, text size and edit-mode table, so a jump far down or
a windowed model's rows read back from disk measure nothing (the ws-2000 probe measured 197 never-shown
rows in 45 edits, about 26 ms each, before). A row's own measured height always wins over its shape's.
Nil (the default, and for any row the closure can't promise, such as wrapping text at accessibility
sizes: the closure is asked at the text size each row is sized at, so a change of size asks again)
measures the row itself. Shapes are kept per table (at most 64; past that the table starts
again) and dropped with their text size. In debug builds the second row of each shape per table is
measured too, and a different height is logged (`shapeMismatches`), not asserted.
`PagedListHeightShapeTests`.

## Context menu and edit mode

`.pagedContextMenu { item in UIMenu? }` builds a row's long-press menu from its value as the menu
opens (nil: no menu for that row). `.pagedEditable { item in Bool }` makes the screen's `EditButton`
show the delete control on the rows it accepts, which reveals their trailing swipe actions. While a
row's `.pagedContextMenu` menu is open (not a row's own SwiftUI `.contextMenu`), a reorder waits as it does under a finger (`.pagedHoldsReorders()`) and lands when
the menu closes; a scroll asked from the screen, the status bar's scroll to top and the newest-rows slide hold them the
same way until they end. A list with no
`.pagedContextMenu` answers none of UIKit's menu methods, so rows with their own SwiftUI `.contextMenu`
keep theirs.

## Stress bench

`PagedListStressUITests` scroll the lab under a `PagedStressSource` load (`-cmux-mobile-paged-lab-stress`):
every direction (down, up) × speed (slow held drags, medium short flings, fast flings) × load:

| Load | What arrives while the reader scrolls |
|---|---|
| `flood` | 40 newest rows/s, 120 edits/s (head, middle, tail; half change a row's height), 20 mid-list inserts/s, 6 removals and 6 moves/s, a 1000-edit burst every 2 s, pages with 50–800 ms jitter, every 9th page failing, a page that repeats a row, rows taller than the screen |
| `edits` | 300 edits/s and a 2000-edit burst every 2 s |
| `inserts` | 80 mid-list inserts/s, 20 removals and 20 moves/s |
| `busy` | `flood` with the main thread busy 4 ms of every 50 (hitches measured, not judged) |
| `sections` | `flood` on a list of sections (runs of 8 rows, a "New" section at the newest end; a `.down` list grouped with footers), under a header above every section whose height changes every 1.5 s: every change can add, split, empty or retitle a section above the reader |
| `huge` | 100,000 rows in pages of 200, in a 300-row window, with 10 newest rows/s, 60 edits/s, 10 mid-list inserts/s, 5 removals and 5 moves/s and a 1000-edit burst every 2 s |

The lab's probe measures, after every layout pass, how far the row being read moved on screen beyond
what the scroll explains (the finger, a fling's deceleration, scroll to top, the list's own slide or
ride). Corrections the list makes (anchoring, height changes, staying on the newest row when a page
lands above it) are not explanations: a frame where a correction left the row off its place is a
shift. An offset move inside an update or a layout pass (a row above that sized itself, UIKit's own
batch-update or self-sizing adjustment) is never the finger or a fling, which move it between passes,
so it is a correction too (the layer's layout around `layoutSubviews` counts as the pass). The sample is taken once per update and once per layout pass, after the
list's corrections, on the row the list keeps still: the top of the row being read, or, for an `.up`
list at its newest row, the bottom of the lowest row on screen (the list keeps that on the bottom edge,
and a row there that grows grows upward). A `.down` list mid-slide keeps its rows the same way. In the lab, `worstShift` names what the list was
doing in the worst frame, with a trail of every offset move since the frame before and how the
measure read it (`c` correction, `o` the list's own move, `U`/`L`/`S` inside an update, a layout pass
or the layer's layout, `p` a layout adjustment UIKit announced, `d`/`t`/`u` a drag, a resting finger
or a fling, `K` UIKit moving the offset further inside the finger's or the fling's own set of it (it
sizes rows above as they come into view and moves the content by as much: nothing moves on screen),
`n` none of these; `A` is an adjustment announced, `^` one made inside another scroll callback). A case fails above 0.5 pt in any frame, or above
10 ms of hitches per second. The landing measure (`landing_shift_pt`) judges a landing at rest only: when the finger, a fling or the list's slide moved the offset before it is read, the per-frame measure judges it. Each case prints `PAGEDLIST STRESS-<direction>-<speed>-<load> {…}`;
`scripts/bench/cmux-bench ios-pagedlist --host fleet --arg ref=SHA` runs the suite on a fleet
simulator and records the rows (frame_shift_pt, shifted_frames, landing_shift_pt, hitch_ms_per_s,
worst_frame_ms, dropped_frames, in_memory_rows, disk_bytes).

## Apple's list optimizations

| Optimization | Used | Why |
|---|---|---|
| Cell reuse, diffable data source; a changed row's cells (on screen, prepared ahead) configured in place (no snapshot), `reconfigureItems` when rows also move | Yes | Changed rows keep their cell; no fade; a live value costs no layout pass |
| Self-sizing with a per-value height cache | Yes | A row back in view takes its height without a sizing pass |
| `contentOffsetAdjustment` on self-sizing | Yes | The reader stays put when a row above changes height |
| `UICollectionViewDataSourcePrefetching` | Yes, `.pagedPrefetch { ids in } cancel:` | Screens with per-row images or avatars start loading before the row shows |
| `selfSizingInvalidation = .enabledIncludingConstraints` | Yes | A SwiftUI row that grows in place (an edit, a streaming row) resizes itself with no snapshot apply, and the layout keeps the reader |
| `applySnapshotUsingReloadData` | No | It drops the diff and the reader's anchor: worth it only for a full replace with no rows in common (a filter switch on a huge list), which a screen can do by giving a new model |
| Diffing off the main thread | No | Changes coalesce to one apply per run-loop turn, over the rows shown (the window, with a bounded model); UIKit applies a snapshot on main either way, and the stress bench's hitch numbers show whether it needs to move |
| Measuring heights before rendering | Partly (the cache) | A SwiftUI row can only be measured on the main thread by building it. Pre-measuring rows ahead of the reader in idle time is possible later if fling numbers need it |

## Why UIKit under SwiftUI rows

- **SwiftUI `List` / `ScrollView` + `LazyVStack`:** a prepend at the top moves the content. `scrollPosition(id:)`
  restores it a frame later, which shows as a flicker. `LazyVStack` estimates the heights of rows it has not
  built, so scrolling up into them jumps. There is no hook to adjust the offset while a row
  self-sizes. Swipe actions exist only in `List`.
- **`UICollectionView` + diffable data source + the list layout (chosen):** the same base as the workspaces list
  (`WorkspacesCollection`, with height cache and swipe actions) and the Feed (`UITableView`). It gives native
  swipe actions and scrolling, and one subclass hook (`invalidationContext(forPreferredLayoutAttributes:)`)
  keeps the reader in place. Rows stay SwiftUI through `UIHostingConfiguration`, so screens write SwiftUI
  only.
- **A fully custom layout** (the chat transcript's `ChatTranscriptLayout`) is needed only where rows lay out off
  the main thread (markdown blocks while streaming). It already keeps the reader in place the same way.

## Screens

Survey of every list in `cmux-next-ios/` that pages, could page, or grows live (2026-11-17), in
migration order: where PagedList clearly applies and the change is small comes first.

| # | Screen | Direction | State |
|---|---|---|---|
| 1 | Agent Chats (`AgentChatsScreen`) | down | **On PagedList.** Older chats load as you scroll; the Show Older Chats button is gone. The edge shows a failure with Try Again instead of an alert |
| 2 | Cloud machine chats (`CloudMachineChatsList` in `CloudChatsScreen`) | down | **On PagedList.** acpmux sends the page (`CloudChatList.newest`, `_acpmux/sessions` with a `limit`); as you scroll near the end the screen asks for 100 more (`CloudChatList.pageSize`); Show Older Chats is gone. While that read runs the end spins; if it failed the end offers Try Again, which reads it again. A failed read of the chats already drawn keeps its Retry line over them. Gallery `-cmux-mobile-paged-screen cloudchats:SCENARIO`, tests `UITests/CloudChatsPagedListUITests.swift` |
| 3 | Chief Home conversations (`ConversationsHome` / `MacHomeList`) | down | Next candidate. A SwiftUI `List` of every conversation, re-sorted live as messages land. Not paged by the Mac today; PagedList would keep the reader in place when a conversation moves to the top. Needs its swipe buttons and menus (`HomeRowSwipeButtons`, `HomeRowMenu`) ported to `PagedListAction`s and context menus |
| 4 | Feed (`FeedCollection`, `UITableView`) | down | Already pages older events back from its disk spill (`FeedStore.loadOlder`, 30 rows before the end) and keeps its own off-main row layouts. Keep its table and swipe code until a PagedList port shows equal frame numbers on the FeedStress bench; then page it from the Mac's `hasMore` (`LiveFeed+FullReply`) |
| 5 | Workspaces list (`WorkspacesCollection`) | down | Not paged (it lists all workspaces, already a `UICollectionView` list with a height cache). Move it to PagedList when the Mac pages it |
| 6 | Agent chat transcript / Chief (`ChatTranscriptList`) | up | Not migrated: it lays rows out off the main thread (`ChatTranscriptLayout`, markdown while streaming). **Shares the paging measure** (`pagedScreensToEdge(.up)`) and the same anchor rules. Next: make `PagedListController`'s layout pluggable and move the transcript's controller onto it |
| — | Artifacts (`ArtifactsBrowser`, terminal `ArtifactsSheet`) | — | Not paged: a session's artifacts, bounded and filtered on the phone |
| — | Cloud machines, Cloud automations, the Cloud chats machine picker (`CloudMachinesScreen`, `CloudAutomationsScreen`, `CloudChatsScreen`) | — | Not paged: a team's machines and automations, tens of rows, no growth while open |
| — | Diff (`DiffCodeList`) | — | Not a paged list: one file's lines, with its own virtualized layout |
| — | Settings pages, sheets and pickers | — | Static lists |
| — | Terminal scrollback | up | Not a list (the Mac holds the scrollback window) |
