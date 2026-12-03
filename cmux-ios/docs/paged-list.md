# CmuxPagedList: the one infinite list

`Modules/Sources/CmuxPagedList` is the list every growing screen uses. It reads pages by cursor,
keeps a capped window of rows in memory, puts the rest on disk, and never moves what the reader
sees. Rows are SwiftUI. The list under them is a UIKit collection view.

It depends only on `CmuxDesignSystem`. Tests are in `Modules/Tests/CmuxPagedListTests`.

## What it guarantees

| Guarantee | How |
|---|---|
| A page or a live row that lands never moves the row being read | The list records the row being read before each update and puts it back after the layout pass. Limit: half a point. |
| A row above the reader that changes height moves nothing | The layout moves the offset by the same amount when a row above the reader's top edge is measured. |
| Memory is capped | With `memory: .window(N)` about N row values stay in memory (at least 120). The rest are ids in memory and values in one file in Caches. All lists share a 1 GB disk cap. Past it a row stays in memory, so nothing is lost. |
| Pages are read once | One first-page read at a time. One older read at a time. A refresh drops the answers it replaced. A repeated cursor or 8 empty pages in a row end the edge. Ids are de-duplicated. |
| No blank edge on a fling | The next page is asked for 2 screens before the edge. |
| An `.up` list opens on, and stays on, its newest row | Every layout pass of a list at its newest end pins it there: keyboard, rotation, a row that grew. |
| New rows at the newest end slide in | A critically damped spring (`Motion.smooth`) on the display link. Reduce Motion jumps instead. A reader who is away is not moved; the indicator counts the rows. |
| Every state is drawn | First page: loading, failed (with Retry), empty. Edge: spinner, failure with Try Again, end label. A screen can draw the first page's loading and failed states itself. |
| A failed first page is read again on its own | Backoff of 1, 2, 4 ... 30 s while the screen is visible. After 10 s the list says why and offers Retry, which reads at once. The failure stays on screen through the reads that follow, until one succeeds. |
| Heights are not measured twice | A row's height is cached for its value and width. |

## How a screen uses it

Rows must be `Identifiable & Equatable & Sendable`. Add `Codable` to use a memory window.

```swift
import CmuxPagedList
import SwiftUI

struct Chat: Identifiable, Equatable, Sendable, Codable {
    let id: String
    var title: String
}

@MainActor
final class ChatsSource: PagedListSource {
    func page(after cursor: String?) async throws -> PagedListPage<Chat> {
        let reply = try await api.chats(after: cursor)            // newest first
        return PagedListPage(items: reply.chats, nextCursor: reply.next)
    }
    // Optional: live changes, and a first page already on the phone.
    // func changes() -> AsyncStream<[PagedListChange<Chat>]>
    // func firstPageNow() -> PagedListPage<Chat>?
}

struct ChatsScreen: View {
    @State private var source: ChatsSource
    @State private var model: PagedListModel<Chat>

    init() {
        let source = ChatsSource()
        _source = State(initialValue: source)   // the model holds its source weakly: keep it
        _model = State(initialValue: PagedListModel(direction: .down, source: source, memory: .window(300)))
    }

    var body: some View {
        PagedList(model) { chat in
            Text(chat.title)
        } empty: {
            Text("No chats yet")
        }
        .pagedRefresh { await model.loadFirst() }
        .pagedOnSelect { chat in open(chat) }
        .pagedIdentifier("chats")
        .task { await model.loadFirst() }   // read the first page
        .task { await model.listen() }      // apply live changes until the screen goes
    }
}
```

The pieces a screen calls:

- `PagedListModel(direction:source:memory:)` or `PagedListModel(direction:memory:loader:)` for a
  windowed model. `PagedListModel(direction:source:)` and `PagedListModel(direction:loader:)` keep
  every row in memory; use them only for short lists.
- `PagedList(model, row:empty:)`, or `PagedList(model, sections:row:empty:)` with
  `PagedListSection.runs(of:key:header:footer:)` to group the window's rows into sections.
- `PagedList(direction:items:phase:edge:loadMore:retry:row:empty:)` for a screen with its own model.
- `.down` puts the newest row at the top (chat lists, workspaces). `.up` puts it at the bottom (a
  chat's history).
- Modifiers: `.pagedRefresh`, `.pagedOnSelect`, `.pagedSwipeActions`, `.pagedAppearance`,
  `.pagedHeader`, `.pagedFooter`, `.pagedSectionHeader`, `.pagedSectionFooter`,
  `.pagedSectionSpacing`, `.pagedBottomAccessory`, `.pagedBottomPinning`, `.pagedNewestIndicator`,
  `.pagedOnAwayChange`, `.pagedEndLabel`, `.pagedLabels`, `.pagedLoadingState`, `.pagedFailedState`,
  `.pagedIdentifier`, `.pagedPrefetch`, `.pagedAnimatesNewest`, `.pagedCachesHeights`, `.pagedProbe`.

Things to know:

- A row, header or accessory gets no environment from the screen. Pass it what it reads. A
  `NavigationLink` inside a row does not push; push from `.pagedOnSelect`.
- A row with no data (a "New Chat" row) is an item like the others. Give the list an enum of row
  kinds.
- A row's id is unique across sections.
- A live source reports changes by id: `.newest`, `.insert(after:)`, `.update`, `.remove`, `.move`.
- `PagedListSpill` and its budget are internal. A screen only picks `PagedListMemory`.

### The first page's states

Without rows (and without a header or footer) the list draws one of three states instead of
rows: loading, failed, empty. The empty state is the screen's (`empty:`). The other two have a
default, and a screen can draw its own:

```swift
PagedList(model) { ... } empty: { ... }
    .pagedLoadingState { LoadingLine("Loading conversations…") }      // default: a centered spinner and label
    .pagedFailedState { failure in                                    // default: glyph, title, message, Retry
        EmptyStateView(symbol: "wifi.slash", title: "Couldn't load", message: failure.message,
                       primary: StateAction("Retry", isLoading: failure.isRetrying, action: failure.retry))
    }
```

- The view gets the list's whole room and is laid out from its top. A view that centers itself
  takes the room (`.frame(maxHeight: .infinity)`).
- When each state shows is the list's rule, the same for the default and the screen's view
  (`PagedListFirstPage.resolve`): a failure shorter than 10 s keeps the loading state; once shown,
  the failure stays while the page is read again (by the list or by Retry), so it does not blink
  to the spinner; a page still loading never shows the empty state.
- A failure state always offers Retry: `failure.retry` reads now, `failure.isRetrying` is on until
  that read answers. Never draw a failure that only says it keeps trying.

### The first row

A row can read whether it is the list's first row, top to bottom across the sections:

```swift
@Environment(\.pagedListRowIsFirst) private var isFirst
```

Use it for what only the first row has, for example a plain list's separator above its first
row, drawn inside the row (an overlay at its top) so the rows start at the list's top. The list
draws a row again when it becomes the first or stops being it, so the value is never stale. It is
false in a header, a footer and an edge.

## Parts and data flow

```mermaid
flowchart TD
    Source["PagedListSource<br/>page(after: cursor)<br/>changes()<br/>firstPageNow()"]

    subgraph Model["PagedListModel"]
        Order["PagedListOrder<br/>every row id, in order"]
        Window["Window<br/>about N row values around the reader"]
    end

    Spill["PagedListSpill<br/>one file in Caches<br/>shared 1 GB budget"]

    subgraph UIKit["PagedListController (UIKit)"]
        Diff["Diffable snapshot<br/>rows, sections, edge cells"]
        Layout["PagedListLayout<br/>height cache, offset corrections"]
        Anchor["Anchor<br/>record the row being read,<br/>restore it after layout"]
        Spring["PagedListScrollSpring<br/>slide to new rows"]
    end

    Rows["SwiftUI rows<br/>UIHostingConfiguration"]
    View["PagedList (SwiftUI view)<br/>loading, failed, empty states"]

    Source -- "pages, newest first" --> Model
    Source -- "live changes, one apply per run loop turn" --> Model
    Window -- "values that leave the window" --> Spill
    Spill -- "values read back near the reader" --> Window
    Model -- "items, phase, edge, newerEdge" --> View
    View -- "sections and edges on each update" --> Diff
    Diff --> Layout
    Layout --> Rows
    Anchor -- "before and after every snapshot" --> Diff
    Spring -- "offset per frame" --> Layout

    Layout -- "2 screens from the older edge: loadMore()" --> Model
    Layout -- "near the newer edge: loadNewer()" --> Model
    Layout -- "row being read: reading(id)" --> Window
    Model -- "next cursor" --> Source
```

Read it top to bottom:

1. **Source to model.** The model asks the source for a page by cursor. It keeps every id in
   `PagedListOrder` (a linked list, so a change anywhere costs O(1)).
2. **Window and spill.** Only the window's rows are values in memory. A value that leaves the
   window is written to the spill file. A value that enters is read back, off the main thread.
3. **Model to controller.** `PagedList` reads the model's `items`, `phase`, `edge` and `newerEdge`,
   and hands them to `PagedListController`, which applies one diffable snapshot. Changed rows are
   reconfigured in place, not reloaded.
4. **Controller to rows.** Each cell hosts one SwiftUI row. Its height comes from the cache when
   the same value was measured at the same width.
5. **Paging edges.** Two screens before the older edge the controller calls `loadMore()`. The
   model reads from disk if the window's end is not the list's end, else the source's next page.
   The newer edge exists only for a windowed model whose newest rows are on disk; nearing it calls
   `loadNewer()`.
6. **Live changes.** The source's `changes()` stream is applied by `model.listen()`. Changes are
   batched: one list update per run loop turn. A change to a row on disk is kept, not lost.
7. **Anchor restore.** Before each snapshot the controller records the row being read (the first
   row whose top is in view; for an `.up` list at its newest end, the lowest row's bottom). After
   the layout pass it sets the offset so that row is where it was. The controller reports the row
   being read to the model, which keeps its window centred on it.

## What came from the old app, and what changed

The code is the old app's `CmuxMobileDesign/PagedList`, carried over with the same behavior and
public API. Differences:

- Colors, type, spacing and motion come from `CmuxDesignSystem` tokens.
- The spinner is the design system's `Spinner`. The edge's Try Again is a `CapsuleButton` of kind
  `.text`.
- A pressed selectable row draws `Palette.fillPressed`.
- `AutoRetry`, `QuietStatusGate` and `ListPullToRefresh` came along as internal helpers.
- The first page's failure offers Retry (the old one said "Still trying…" with no button), and a
  screen can draw the loading and failed states itself (`.pagedLoadingState`, `.pagedFailedState`).
- A row can tell it is the first (`pagedListRowIsFirst`).

## Testing a list

`PagedListProbe` (`.pagedProbe`) reports what the list does: how far the row being read moved when
a page landed, the per-frame shift beyond what the scroll explains, and how many frames a slide
took. `PagedListShiftLedger` is the account behind the per-frame measure. Unit tests drive
`PagedListController` directly in a window.
