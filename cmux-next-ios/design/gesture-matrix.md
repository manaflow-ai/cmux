# Gesture matrix: which view a touch belongs to

Leo, 2026-11-23: "when i try to scroll in the composer in ios it ... swipes the entire thing down instead of
scrolling through the composer. there are no doubt dozens of ... interactions like this which should've just very
easily been caught and understood and iterated on."

## The rule

The innermost view that can use a gesture owns it, as in the ChatGPT and Claude iOS apps and Safari:

- Text being edited owns every drag that starts on it: a caret or selection drag, a long draft's scroll. A host's
  swipe-down-to-dismiss acts only on a draft that fits or sits at its top (`ComposerTextDragClaim`).
- A scroll view owns drags along an axis it can scroll; its container gets the drag only at that edge (a sheet drags
  down once its list is at the top).
- The back swipe of a pushed full-screen page starts only from the leading edge strip and wins there; a rightward
  drag anywhere else belongs to the page ("Left edge" below, `EdgeBackSwipe`).
- In a workspace, a sideways drag that nothing inside the page can use moves to the tab beside it ("Page swipe"
  below, `ContentPaging`): it is the last owner, after the edge, the bar, text, scroll views and the page's own pans.
- A recognizer that runs simultaneously with others checks where the touch started; "simultaneous with everything"
  is a bug unless that is its whole point (a pinch that never cancels touches).

## Cells

Surfaces: agent chat (pushed and as a workspace tab), Chief, terminal, browser (native and streamed), artifacts,
feed, home and workspaces, sidebar, tab overview and toolbar, sheets, settings. Gestures: vertical pan, horizontal
swipe, edge or content back swipe, long press, pinch, interactive keyboard dismissal, sheet drag, pull to refresh,
bar and card swipes. Only the pairs where two recognizers can both take a touch are cells; the rest have one owner.

Status: OK (right today), FIXED (wrong before, fixed; the PR or the rule named), OPEN (wrong, its PR or issue named).
Test: the UI or unit suite that guards it. #73277 (the 2026-11-22 rollback) removed `GestureConflictUITests` with
`ComposerTextDragClaim` and `NavigationPopExclusion.startsOnOwnDrag`; the suite came back in #76835, and #85748
restored the chat composer's drag claim via `MobileComposerPull` (followed by top-of-draft handoff from the text
view's pan recognizer so row 3b lowers the keyboard from the top of a long draft).

| # | Surface | Region x gesture | Should | Status | Test or PR |
|---|---|---|---|---|---|
| 1 | Agent chat (pushed) | long draft x drag down | draft scrolls, keyboard stays | FIXED (`MobileComposerPull`, #85748: pan yields when text view can scroll down) | `testChat_ComposerLongDraft_DragDown_ScrollsText` |
| 2 | Agent chat (tab) | long draft x drag down | draft scrolls, keyboard stays | FIXED (`MobileComposerPull`, #85748: pan yields when text view can scroll down) | `testWorkspaceChat_ComposerLongDraft_DragDown_ScrollsText` |
| 3 | Agent chat | short draft x swipe down | keyboard goes down | OK | `testChat_ComposerShortDraft_SwipeDown_LowersKeyboard` |
| 3b | Agent chat | long draft at its top x swipe down | keyboard goes down | FIXED (`MobileComposerPull`: text view pan requires composer pull pan to fail, so at top a downward swipe lowers the keyboard) | `testChat_ComposerLongDraftAtTop_SwipeDown_LowersKeyboard` |
| 4 | Terminal | long draft x drag down | draft scrolls | OK | `testTerminal_ComposerLongDraft_DragDown_ScrollsText` |
| 5 | Terminal | composer editing x swipe right | caret moves, no back | FIXED (left-edge rule: the back swipe never starts mid-screen) | `EdgeBackSwipe` kit tests; `testTerminal_ComposerEditing_SwipeRight_StaysInWorkspace` |
| 6 | Agent chat (tab) | composer editing x swipe right | caret moves, no back | FIXED (left-edge rule) | `EdgeBackSwipe` kit tests; `testWorkspaceChat_ComposerEditing_SwipeRight_StaysInWorkspace` |
| 7 | Terminal | wide output x horizontal pan | output pans, no back | FIXED (left-edge rule; in the strip the scroll waits for the back swipe) | `WorkspaceEdgeBackSwipeTests`; UI: row 8's suite |
| 8 | Terminal | wide TUI x horizontal pan | TUI pans, no back | FIXED (left-edge rule) | `WorkspaceEdgeBackSwipeUITests.testWideTUI` |
| 9 | Browser (native) | page x horizontal swipe | mid-screen: the page's; from the edge: page history, then the workspace | PARTIAL (left-edge rule: mid-screen is the page's and the edge is the page's own swipe; WebKit's swipe does not complete the history step yet, "Left edge") | `WorkspaceEdgeBackSwipeUITests.testWebPageWithHistory`, `testWebPage` |
| 10 | Artifacts | code x horizontal scroll | code scrolls, no back | OK (artifacts are presented modally: no back swipe under them) | |
| 11 | Artifacts (multi-file) | code x horizontal scroll vs file pager | code scrolls; pager from outside the code | OPEN | cluster C |
| 12 | Browser (streamed) | page x horizontal pan | page pans, no back; an edge swipe sends the Mac nothing | FIXED (left-edge rule) | `WorkspaceEdgeBackSwipeUITests.testStreamedBrowser` (edge probe's wheel count) |
| 13 | Browser (streamed) | page x pinch | page zooms or tab zoom, one owner | OPEN | cluster A |
| 14 | Tabs | whole screen x pinch | starts only on page or grid content | OPEN | cluster A |
| 15 | Tabs | toolbar x bar swipe | switches tabs, no back | FIXED (left-edge rule: the strip and bar start past the strip) | `EdgeBackSwipe` kit tests; no UI drag on the bar yet |
| 16 | Tabs | overview card x close swipe | card closes, no back | FIXED (left-edge rule) | `WorkspaceEdgeBackSwipeUITests.testOverviewGrid` |
| 17 | Tabs | overview x vertical scroll vs card swipe | grid scrolls | OK | TabsKit CardSwipe tests |
| 18 | Tabs | card x long press vs swipe | menu, or swipe after slop | OK | |
| 19 | Tabs | card x reorder drag vs scroll | scroll before lift | OK | `TabReorderUITests` |
| 20 | Tabs | bottom bar x swipe up | overview zoom, page untouched | OK | TabsKit BarSwipe tests |
| 21 | Agent chat | transcript x vertical / interactive dismissal | scrolls, keyboard follows | OK | `TranscriptTapDismissUITests` |
| 22 | Agent chat | text x long press | in-place text selection, never lifts the bubble or selects a whole chunk | OWNED: lane `ios-long-press-select` (ask-18247cdaa6) | its cells in `GestureConflictUITests` |
| 23 | Agent chat | find field x drag | field edits | OK | |
| 24 | Chief | bubble x reply swipe vs scroll | reply only on rightward bubble drags | OK | |
| 25 | Chief | bubble text x long press | in-place text selection, never lifts the bubble | OWNED: lane `ios-long-press-select` (ask-18247cdaa6) | its cells in `GestureConflictUITests` |
| 26 | Chief | long draft x swipe down | draft scrolls until top | OK | |
| 27 | Chief | back swipe x reply or caret | edge strip only | OK | |
| 28 | Chief settings | text field x content pop | caret moves, no back | OPEN (unverified: UIKit's own delegate) | cluster C |
| 29 | Terminal | TUI x vertical pan vs selection | each owns its touch | OK | `TerminalTUILocalPanUITests` |
| 30 | Terminal | text x long press, handles | in-place selection at the finger, not a whole chunk | OWNED: lane `ios-long-press-select` (ask-18247cdaa6) | its cells in `GestureConflictUITests` |
| 31 | Terminal | key bar x horizontal scroll, joystick | key bar, no back | OK | |
| 32 | Terminal | output x interactive dismissal | keyboard follows | OK | `TerminalKeyboardTUIResizeUITests` |
| 33 | Artifacts | image x pinch, pan, dismiss drag | zoom first, dismiss when fitted | OK | |
| 34 | Feed | row x vertical vs trailing swipe | scroll vertical | OK | `FeedSwipeActionsUITests` |
| 35 | Feed | reply field x drag vs row swipe | text owns it | OPEN | cluster B |
| 36 | Feed | command card x horizontal scroll vs row swipe | code scrolls | OPEN | cluster B |
| 37 | Feed | jump in flight x tap on a control | control works | OPEN | cluster B |
| 38 | Feed | row x tap on a control vs row open | control wins | OPEN | cluster B |
| 39 | Feed | top x pull to refresh | only from the top | OK | |
| 40 | Feed | list x interactive dismissal | keyboard follows | OK | |
| 41 | Home, workspaces | search results x drag with keyboard | keyboard follows the finger (interactive) | OPEN | cluster C |
| 42 | Home, workspaces | rows x scroll, swipe, long press | native | OK | `WorkspacesListUITests` (`HomeRowSwipeUITests` until Home's list became the Chief tab, 2026-12-06) |
| 43 | Home, workspaces | top x pull to search, refresh | only from the top | OK | |
| 44 | Sidebar | search field x rightward drag | caret moves, drawer stays shut | OPEN | cluster B |
| 45 | Sidebar | drawer pan x simultaneous scroll views | only the touched scroller | OPEN | cluster B |
| 46 | Sidebar | RTL x drawer vs row actions | same direction rule | OPEN | cluster B |
| 47 | Sidebar | edge x two-axis scroller | back only once the edge swipe began | OPEN | cluster B |
| 48 | Sidebar | content x drawer vs vertical scroll | scroll vertical | OK | |
| 49 | Sheets | agent chooser, devices list x drag | list scrolls first (`.presentationContentInteraction(.scrolls)`) | OPEN | cluster C |
| 50 | Sheets | Chief message x drag down with a draft | keeps the draft (confirm or refuse) | OPEN | cluster C |
| 51 | Sheets | prompt edit `TextEditor` x sheet drag | editor scrolls, sheet at top | OK | |
| 52 | Sheets | task options, artifacts x drag | list first | OK | |
| 53 | Settings | lists x pull to refresh | only from the top | OK | |
| 54 | Shell tabs | content x tab switch | tab bar only | OK | |
| 55 | Workspace | leading edge x back | back, from every tab kind; a cancelled swipe keeps keyboard, dock and scroll | FIXED (left-edge rule) | `WorkspaceEdgeBackSwipeUITests` (every kind, light and dark) |
| 56 | Workspace | page x sideways swipe | the tab beside it, unless something inside the page takes the drag (key row, a scroller that can still scroll, text, a wide TUI, a web page or simulator); the edge stays the back swipe's | NEW (page-swipe rule) | `ContentPagingUITests`, `ContentPagingTests`, `WorkspaceContentPagingTests` |
| 57 | Chief (tab root) | team drawer swipe x reply swipe, send times, message box | from the edge strip (over a message too) or empty space: Teams; on a message: reply; leftward: send times; on the message box: the text's | FIXED ("Team drawer") | `ChiefTeamsSwipeUITests`, `TeamDrawerSwipeTests` |

Totals: 58 cells. Rows 5-8, 12, 15, 16 and 55 are fixed by the left-edge rule (2026-12-05) and 9 in part (WebKit's
history step stays open); 10 is OK (modal); 11, 13, 14 and the rows of clusters B and C stay open.

## Left edge

Aziz, 2026-12-04: "ensure that the native drag backward navigation from the left works, and works gracefully, for all
kinds of tabs that are opened in a workspace on iOS".

One owner per touch that starts at the leading edge of a workspace (`EdgeBackSwipe` in CmuxMobileDesign, applied by
`WorkspaceBackSwipe` in CmuxMobileWorkspaces):

1. The back swipe to Workspaces starts only in the leading 20 pt strip. iOS 26 and 27 drive it with
   `interactiveContentPopGestureRecognizer`, which UIKit lets start anywhere and asks to begin only once the finger is
   about 30 pt in (verify/imsg-parity.md), so the strip is judged where the finger went down. A rightward drag that
   starts anywhere else is the page's.
2. In the strip the back swipe wins: the page's pans, swipes and scroll views wait for it to fail (the pops' delegate,
   `shouldBeRequiredToFailBy`, asked only for a touch the swipe tracks). The simulator streamed into a tab takes raw
   touches, so it holds a finger in the strip until the swipe begins (dropped) or fails (sent from where it went down).
3. A web page on this iPhone with history (`allowsBackForwardNavigationGestures && canGoBack`) keeps the edge for
   its own swipe through its history, as Safari does; with none the swipe leaves the workspace. WebKit's swipe does
   not complete the step yet (table below). The Mac's streamed browser has no
   phone-side history: its edge swipe leaves, and its page gets no wheel input from it.
4. The swipe is the pops' delegate only while the workspace is the screen on top; it hands them back to their own
   delegates when the workspace leaves (as Chief does). The terminal's key bar keeps its drags
   (`NavigationPopExclusion`).

| Tab kind | Edge swipe | Mid-screen rightward drag | Before (base b04a67d4, iPhone 17 Pro Max) | Test |
|---|---|---|---|---|
| Terminal, keyboard down / up | back; a cancelled one keeps keyboard, first responder, dock, scroll | the page's | no failure in the suite | `testTerminal`, `testTerminalKeyboard` |
| Agent chat, keyboard down / up | back; same | the page's (code and table scrollers, question cards) | a mid-screen drag left the workspace | `testAgentChat`, `testAgentChatKeyboard` |
| Web page (native), no history | back | the page's | no failure in the suite | `testWebPage` |
| Web page (native), with history | the page's own swipe takes it; the workspace stays. WebKit's swipe slides the last page in, then snaps back without the history step (OPEN: same on the base; the toolbar's Page Back goes back). With the history used up, the swipe leaves | the page's | a mid-screen drag left the workspace; the edge swipe did nothing | `testWebPageWithHistory` (`history` is an expected failure) |
| Streamed browser | back; the Mac gets no wheel input | the page pans | the edge swipe never left and sent the Mac wheel input (about 20 events a swipe) | `testStreamedBrowser` |
| Simulator | back; the simulator gets no touch | the simulator's | no failure in the suite | `testSimulator` |
| Screen Sharing | back | the list's | no failure in the suite | `testScreenSharing` |
| Still connecting | back | nothing competes | a mid-screen drag left the workspace | `testStillConnecting` |
| New tab | back | as its kind | a mid-screen drag left the workspace | `testNewTab` |
| Overview grid | back | a card's swipe | no failure in the suite | `testOverviewGrid` |
| Wide full-screen terminal app | back | the app pans | the edge swipe never left (the app's pan took it) | `testWideTUI` |

The UI tests are `WorkspaceEdgeBackSwipeUITests` (light and dark, each with a cancelled edge swipe, a mid-screen
drag and a completed edge swipe, on iPhone 17 Pro Max and iPhone 16e); the decisions are unit tested in
`WorkspaceEdgeBackSwipeTests`. On the base the suite failed 8 of 13 kinds; with the rule, all but WebKit's history
step pass.

## Page swipe

Aziz, 2026-12-05: "rex terminal on ios lets me move between pages via horizontal paging gestures. not just via the top
toolbar drags. build this for cmux next iOS."

A sideways drag on a workspace's page moves to the tab beside it, as a paging scroll view turns its pages: the page
follows the finger 1:1, a fling (300 pt/s) or a release past half the page turns it, anything less springs back, and past
the first or the last tab it rubber-bands (never onto New Tab). The strip's row follows the page, and the landing is
the strip's own (`stripReleased`), so the title, the selected chip, the haptic and the keyboard rule are a strip
swipe's. The pan (`ContentPager`, TabsKit) is a UIKit recognizer on the screen's view controller's view, so it sees
every page, UIKit or SwiftUI, and is ordered against their recognizers in UIKit's terms. Who keeps a touch, in order:

1. The leading 20 pt strip: the back swipe ("Left edge"); the page swipe never starts there.
2. The top bar band: the strip's own drag and the bar's swipe up.
3. Text being edited (a first-responder text view, any text field): caret, selection, a long draft's scroll.
4. A finger held still for more than 0.35 s before it moved: a press (selection, a menu, a lift).
5. A scroll view under the finger that can still scroll that way (a code block, a table, a wide output): it scrolls;
   at its edge the next drag pages. Its pan waits for the page swipe to fail, which it does at once where the scroll
   view can scroll.
6. A UIKit pan of the page's own under the finger (a wide full-screen app's sideways pan, selection handles): the page
   swipe waits for it to fail.
7. What the workspace keeps (`WorkspaceContentPaging`): the terminal's key row and joystick (`NavigationPopExclusion`)
   on every kind; a web page (this iPhone's and the Mac's streamed one) and a streamed simulator keep sideways drags
   on the page, since their carousels, maps and the simulated phone take touches UIKit cannot see; their bottom row
   pages, as Safari's address bar swipes between tabs.

| Tab kind | Sideways drag on the page | On its row above the toolbar | Test |
|---|---|---|---|
| Terminal | pages (a wide TUI pans first) | key row scrolls, never pages | `ContentPagingUITests` `agent-terminal`, `key-row` |
| Agent chat | pages (code and table scrollers first) | composer text keeps it | `ContentPagingUITests` `agent-agent` |
| Web page (native, streamed) | the page's | the bottom row pages | `ContentPagingUITests` `web-content`, `browser-row` |
| Simulator | the simulator's | pages | `WorkspaceContentPagingTests` |
| Screen Sharing, still connecting, new tab | pages | | `WorkspaceContentPagingTests` |

The keyboard stays through a swipe that springs back (the page keeps taking input during its own swipe) and goes down
when the swipe lands on another tab, as every tab switch lowers it (`TabSwitchKeyboard`). VoiceOver's three-finger
swipe left and right moves one tab (`accessibilityScrollAction`) and says the tab's name and place. Reduce Motion: the
settle is a short ease, no spring. Settings > Developer > Switches > Swipe Between Tabs (`tabs.contentPaging`, on)
turns it off.

## Team drawer

Aziz, 2026-12-07: "swiping teams sidebar doesnt work when chief tab is focused". The drawer opens by a rightward swipe
at every tab root. Chief's root is a conversation whose own rightward drag (on a message) replies, so the two share
the swipe (`TeamDrawerSwipe` in CmuxMobileDesign, applied by `SidebarContainer`; the content names its drags through
`TeamDrawerSwipeSharing`):

1. From the leading 20 pt strip (`EdgeBackSwipe.stripWidth`, judged where the finger went down) the drawer goes
   first: the content's drags wait for its pan to fail, so an edge swipe opens Teams even over a message.
2. Anywhere else the content goes first: the drawer's pan waits for the reply swipe to fail. On a message it begins
   and replies; on empty space (beside a message, an empty conversation) it fails at once and Teams opens. Its angle
   rule is ChatKit's (18 degrees), so a slanted drag on a message is the drawer's.
3. A drag that starts on a text field or an editing text view (the message box) is the text's.
4. The transcript's scroll pan, which shows the send times on a leftward drag, runs beside the drawer's pan as every
   list's does; the drawer opens only on a rightward drag, so leftward drags keep the send times.
5. A conversation pushed over the root shares nothing: its edge swipe is the back swipe (row 27).

Opening Teams, by the swipe or the button, lowers the card's keyboard: it would cover the bottom of the team list.

## Open clusters

- A, tabs and streamed browser (13, 14): `ZoomPinchGesture` takes pinches on the toolbar, cards and the streamed
  page. Let the pinch start only on page or grid content. (12, 15 and 16 are fixed by the left-edge rule.)
- B, feed and sidebar (35-38, 44-47): parent recognizers that never look at the touched view.
- C, sheets, lists and Chief settings (11, 28, 41, 49, 50).

The cluster PRs are linked here as they open.
