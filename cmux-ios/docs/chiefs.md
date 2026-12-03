# CmuxChiefsFeature: the Chiefs tab

The first tab. Two screens: the list of Chiefs (the design of the current app's Home, Chiefs
only) and the conversation with one Chief.

## The list

```mermaid
flowchart TD
    Screen["ChiefsScreen<br/>bar, search, dialogs, create"]
    List["ChiefsList<br/>PagedList + header"]
    Tiles["PinnedChiefs / ChiefTileGrid<br/>pinned Chiefs as tiles"]
    Row["ChiefListRow → ChiefRow<br/>dot, monogram, name, stamp, preview"]
    Actions["ChiefRowActions / ChiefRowMenu<br/>swipe and long-press"]
    Notes["ChiefsListNotes<br/>creating row, error line, empty note,<br/>Show Hidden, refresh banner"]
    Feed["PagedFeed&lt;Chief&gt;"]
    Port(["ChiefRepository"])

    Screen --> List
    List --> Tiles & Row & Notes
    Row --> Actions
    List --> Feed --> Port
    Actions --> Port
    Screen -- "create()" --> Port
```

- **One list, two looks.** Pinned Chiefs come first from the repository and draw as tiles in the
  list's header; the rest are rows. The order is the repository's, so the list never sorts.
- **Rows only offer what works.** `ChiefRepository.offers(_:for:)` says which of read, pin, alerts
  and hide a Chief takes; a row shows only those, so there is never a control that does nothing.
- **Creating is instant.** Compose calls `create()`; a "Creating…" row shows until the Chief
  exists, then the shell opens it. A refusal shows as one line at the top of the list.
- **Time stamps** follow Messages (`ChiefListStamp`): the clock today, "Yesterday", the weekday
  within a week, then the date.

## The conversation

```mermaid
flowchart LR
    Screen["ChiefConversationScreen<br/>header, page menu, info page"]
    Model["ChiefConversationModel<br/>bar state, retry, text zoom"]
    Container["ChiefConversationContainer<br/>hosts the library's controller,<br/>live bubble, status bar"]
    Lib[["CmuxConversation<br/>ConversationStore +<br/>ConversationViewController"]]
    Backend["ChiefConversationBackend<br/>port → library backend"]
    Port(["ChiefConversation"])

    Screen --> Model --> Container --> Lib
    Lib --> Backend --> Port
    Model --> Port
```

- **The library draws the transcript** (bubbles, tapbacks, the composer, paging older messages,
  trimming the window). The feature adds what is Chief's: the header, the live reply bubble while
  a turn runs, the Try Again bar, the page menu and the info page.
- **`CmuxDomain` knows no library type.** `ChiefConversation` speaks in small domain values;
  `ChiefConversationBackend` is the one place that maps them to the library's.
- **One conversation object per Chief** (`ChiefConversations.conversation(for:)` returns the same
  one each time), so a draft and a running turn survive leaving the screen.

## Known gap

The library trims its window only while the reader rests at the bottom; scrolling far up grows
it. The fix is a two-ended window in the library's store.
