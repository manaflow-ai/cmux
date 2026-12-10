# cmux next input: specification and verification

Status: implemented 2026-09-29. Code: the value checks (`InputObservation`, `InputInvariants`: the model,
transition and world checks) are in `Packages/macOS/CmuxNext/Sources/CmuxNextFocus/` (moved there in #31265).
The key routing checks and `step` (`InputInvariants+Routing.swift`, which read `KeyRouter`), the journal, the
monitor and replay are in `Packages/macOS/CmuxNext/Sources/CmuxNextApp/InputVerification/`. The model and
fuzzer tests (`Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/InputModel/`, `InputModelFuzzTests`) were
deleted in 36f2381bf1a6 (2026-10-09); sections 6 and 7 describe them as they were.

The state machines own their parts: `FocusCoordinator` and `KeyRouter` (focus.md), the omnibar
(focus.md section 7), `TerminalAttachMachine` (state-audit.md T3-T5). This document states what
must hold for all of them together, and how every build proves or catches it: a journal of all
input, a monitor that checks the live app after each settle, replay against the pure reducers,
and model-based fuzzing of the composed system. It adds no second owner of any state.

## 1. Combined state

Per cmux window: the `FocusState` (topology, focused pane, target, overlay stack, expectation,
drag restore, browser focus mode, generation), AppKit's first responder (classified by
`FocusResponderClassifier`), whether the window is key, `LayoutModel.focusedPane`, the tabs whose
Ghostty surface has focus, the page the applier gave Chromium focus to, and the tab each pane
presents (`currentTabKey`). App-wide: `NSApp.keyWindow` and what owns it, `paletteOpen`, the active
window (`WindowManager.active`) and the published registry context. Per browser tab: the
`OmnibarState`. Per terminal view: its `TerminalAttachMachine`.

`InputObservation` is this state as a value. `InputObservationBuilder` reads it from the live app;
the fuzzer's world model produces the same value, so both are checked by one `InputInvariants`.

## 2. Invariants

Ids are stable: reports, logs and tests use them.

### 2.1 Model (every reduction; replay; fuzzer)

| Id | Rule |
| --- | --- |
| F1 | While an overlay is open it is the keyboard target (`resolved == .overlay(top)`). |
| F2 | Focus names a pane in the topology; a pane-scoped target names that pane's selected tab. Focus is never on a removed pane, tab or window. |
| F3 | A window with panes has a focused pane (for pane-scoped targets). |
| F4 | The target fits the selected tab: terminal on a terminal, page, address bar and find bar on a browser tab. The state never keeps `addressBar`/`findBar` off a page. |
| F5 | No expectation survives a newer user intent (no focus steal). |
| F6 | Browser focus mode names only tabs the window shows. |
| F8 | The omnibar has focus exactly when AppKit's responder is its field, and then the model targets `addressBar(pane, tab)` (outside overlays). |

Exactly one keyboard target per window holds by construction: `resolved` is a single value of
`FocusState`.

### 2.2 Transitions (T)

| Id | Rule |
| --- | --- |
| T1 | An `expect` from an older generation changes nothing. |
| T2 | `windowKey`, `appActive`, `overlayOpened/Closed` and `contentPresented` never move focus; a responder report under an overlay never moves focus. |
| T3 | The intent generation never decreases. |

Allowed transitions, by event (the reducer, `FocusReducer.swift`):

| Event | May change |
| --- | --- |
| `topology` | workspace switch: remembered or first pane, target `content` (keyboard sidebar kept), drag dropped; focused pane removed: most recently focused survivor, else next, else previous; selection change on the focused pane: chrome target falls back to `content`; expectation lands |
| `focusPane`, `selectTab`, `focusTarget` (user sources) | pane and target, bumping the generation; `selectTab` selects only a tab its pane holds (B1) |
| `responder` | pane and target to what AppKit chose, unless an overlay is open; `windowOrNone` only re-applies |
| `expect` | lands at once or when its surface/tab appears, only in its generation |
| `dragBegan` / `dragEnded` | cancel restores pane and pane-scoped target unless a keyboard, CLI or palette intent happened during the drag (B6); drop focuses the dropped tab away from its source pane |
| `overlayOpened/Closed`, `windowKey`, `appActive`, `contentPresented` | nothing but re-applying effects |
| `toggleBrowserFocusMode` | focus mode of a shown page |

### 2.3 Attach (A, per terminal view; `AttachOracle`)

| Id | Rule |
| --- | --- |
| A1 | Input is neither lost, duplicated nor reordered: the bytes sent (all links, in order) followed by the queue equal the accepted input; input is dropped only after close or over the 4 MiB queue cap. |
| A2 | Input and geometry go only to the live link, never before its replay or after its detach. |
| A3 | Every opened link is detached exactly once. |
| A4 | A closed attachment holds no queue and sends nothing. |

### 2.4 Key routing (K; `KeyRouter`)

| Id | Rule |
| --- | --- |
| K1 | Tier 0 keys always reach the router, whatever has the keyboard. |
| K2 | Tier 1 keys reach the router unless the focused page is in browser focus mode. |
| K3 | Tier 2 never runs while a text input (address bar, find bar, sidebar field, sheet, rename) has the keyboard or in browser focus mode. |
| K4 | Main-menu key equivalents follow the same tier rules (`allowsMenu`); over a text panel tier 2 never runs. |

Tab keys that a creation hold keeps (`CreationInputBuffer.reduceTabKeys`, `CreationInputBuffer.closeKeyActsNow`;
the rule: an act never runs before the act of a key that the person pressed before it). While a hold
of the window's keys keeps a New Tab key, a Close Tab key that the person presses in the same pane is kept behind it.
At the hold's end the Close Tab key and the newest kept New Tab key of that pane before it go together as a pair: no
tab is made and no tab is closed. A key of another kind between them stops the pairing for the New Tab keys before
it. A kept Close Tab key with no New Tab key to pair with stays at a normal end and runs in its order; at a forced
end (the reply bound, the hold's limit, the focus left the content) it is dropped, counted and logged, and it closes
no tab that was there before the keys. The pane of a key is the pane that had the focus at its press: keys of two
panes make no pair. A pane that changes with no focus move of the person is not another place:
a key that the hold keeps for a new workspace's terminal is a key of that terminal's pane from the hold's
end on, and while the window shows that workspace a Close Tab key is kept behind such a key that makes or closes a
tab. A Close Tab key in a pane with no kept tab key of that pane is not kept: the hold ends, the kept
keys run first, then the key closes its own pane's tab. A Close Tab key in a panel of the window is the panel's key
and is never kept. Two paths take kept keys with no pair: a creation whose own view takes its keys before the hold's
end runs them in the order of the presses, and the end of a closed window makes no tab and closes no tab for them.

### 2.5 World (live AppKit, after settle; monitor and fuzzer)

| Id | Rule |
| --- | --- |
| W1 | AppKit's first responder is what the model targets: the terminal or WebKit page view, the address bar, find bar, sidebar or field; for a Chromium page the parent window keeps no responder; for an empty pane no view inside a pane. |
| W2 | `LayoutModel.focusedPane` equals the model's pane. |
| W3 | Ghostty focuses exactly the model's terminal, and only in the key window. |
| W4 | Chromium focus is on exactly the model's page (checked outside overlays). |
| W5 | Only the window AppKit made key has `windowKey`; a Chromium page window has the keys only when its page is the target; a panel or sheet has the keys only over a window whose overlay stack has it. |
| W6 | The palette is open exactly when one window's stack has `.palette`; a window has a sheet exactly when its stack has `.sheet`. |
| W7 | The window that owns the keyboard (itself, its page window, panel or sheet) is `WindowManager.active`, and its context is the published one. |
| W8 | Every shown pane shows its selected tab, and that tab is in the pane. |
| W9 | The focused pane presents the targeted tab within a settle (monitor only: a window unsettled at a check and at its confirmation is stuck). |

A window whose focused pane does not present the targeted tab yet is unsettled: W1-W4 wait, and
the monitor reports W9 when it stays so.

### 2.6 Geometry (G, live AppKit, after settle; monitor)

| Id | Rule |
| --- | --- |
| G1 | Every visible Chromium page window covers its pane's page area in screen coordinates, within 1 point, and no visible page window covers no pane, after every window move or resize from any source: a drag, an Accessibility client such as Rectangle, a display, Space or fullscreen change. |

G1 is `ChildPageGeometry` (owned by the browser child-window work, also reported by `debug.layers`
and checked by `debug.window.ax_set_frame`); the monitor samples it per window so each violation
names its window, and skips a window in a live resize (the check runs after the resize ends). The
frame-sync code owns the geometry; G1 only observes it.

## 3. Input journal

`InputJournal.shared`: a ring of 4,096 `InputJournalEntry` values with a sequence number and
`CLOCK_UPTIME_RAW` nanoseconds. It records every event `CmuxApplication.sendEvent` receives
(before the key router can consume it: key down/up/flags with key class and modifier classes, see privacy below;
mouse down/up/drag/scroll in window-local top-left points, drags and scrolls merged per run),
every focus reduction with the resulting `FocusDigest` plus a full `FocusState` checkpoint every
64 reductions per window, suppressed responder echoes, page focus the applier gives or takes
(WebKit, Chromium, Chromium key window), every attach reduction (event, link, byte count, phase
after), cmux window frames after a move or resize (a run merged into one entry), desync markers,
and automation markers.

Recording is on in debug and tagged (dogfood) builds, off in release builds;
`CMUX_NEXT_INPUT_JOURNAL=0|1` overrides. Disabled, each hook is one relaxed atomic load and
builds no payload.

Privacy: typed text never reaches the journal, `debug.journal` or a desync report on disk. A key
record carries its phase, class (`letter`, `digit`, `punctuation`, `space`, `named`, `modifier`,
`other`) and modifier classes. The key code is kept only for shortcuts (Command or Control held),
named keys (Return, Tab, Escape, Delete, arrows, function keys) and modifiers, whose code is not
text; plain typing, with or without Shift or Option, has no key code and no characters. This
covers terminal and omnibar typing, which reach the journal only as these key records; attach
records carry byte counts, never bytes, and omnibar text is not journaled. The one opt-in is
`CMUX_NEXT_INPUT_JOURNAL_CHARACTERS=1` in a debug build: it records characters and key codes for
that launch only, and nothing persists it. `InputPrivacyTests` checks the redaction.

## 4. Invariant monitor and desync reports

`InputInvariantMonitor` runs after any focus reduction that changed the focus or had effects,
key-down, mouse down/up, content presentation, or cmux window move, resize, screen change or
deminiaturize, at one deadline 200 ms after the last of them (no display link, no per-frame
step). It checks sections 2.5 and 2.6 (which include 2.1) on `InputObservationBuilder.observe`.
A violation seen once is checked again one settle later; only a violation present in both
checks is reported, once until it clears. The check walks every window and pane, so it runs by
itself only in debug builds; in any build `debug.desync` (`check`, `report: true`) runs it on
demand. Release builds keep the automatic check off (lead decision 2026-10-18, perf-focus cx-8w027.2):
no scan of every window per input in a release build.

A report is written to `~/Library/Logs/cmux-next/<tag or release>/desync/desync-<UTC>-<n>.json`
(newest 50 kept, written off the main thread): the violations, the observation, the last 512
journal entries, journal stats, and `debug.focus` and `debug.surfaces` at capture time. Debug
builds log a fault per violation, release builds (on demand only) an error.

Control socket:

| Method | Does |
| --- | --- |
| `debug.desync` | counts, report paths and summaries; `check: true` runs the world check now; `report: true` captures a report when something is broken (`force: true` always); `full: true` returns the latest report; `clear: true` |
| `debug.journal` | stats and the last `last` entries (default 200); `marker: "<text>"` appends a marker; `clear: true`. An entry the encoder refuses comes back in its place as `{seq, window, encodeError}` (the encoder's error, which names the field), never as a null page |
| `debug.replay` | replays the in-memory journal (`source: "report"`: the latest report's) against the reducers (section 5) |
| `debug.mouse` (DEBUG) | synthesized mouse input (below) |
| `debug.input_dispatch` (DEBUG) | what reached the app's input dispatch since launch (`dispatched`: scrolls, key-downs, clicks, others), whether a scroll or any input is under way, whether the interactivity policy holds background work for input, and the focus moves counted as the person's. A bench reads it around the input it synthesizes (below) |

`debug.mouse` posts mouse events to the app's own event queue, so they take the real path:
`CmuxApplication.sendEvent` (journal), local monitors (the layout's focus-on-mouse-down), the
window's `sendEvent`, hit testing and tracking loops. Params: `window`, a point as `x`,`y`
(window-local top-left points, as journaled) or `pane` (its content's center), `action`
(`click`, `double_click`, `down`, `up`, `drag` with `to_x`,`to_y`,`steps`, `scroll` with `dx`,`dy`),
`button` (`left`, `right`), `modifiers`. The user's pointer never moves. A click lands in a
Chromium page window only when the page window is under the point in AppKit's hit test; clicks
at a page's position in the parent reach the parent's host view.
A `scroll` is sent, not posted: it goes through the application's `sendEvent` before the verb
replies, so a caller reads the result at once.

### Where each synthesized-input verb's event enters

A person's event enters at `CmuxApplication.sendEvent`: the journal, the input dispatch context
(`InputDispatchContext`, which the app asks before it runs background work under input), then
`NSApplication.sendEvent`, which runs every local event monitor (the hover cards' dismissal, the
interactivity policy, the layout's strip and row scrolls) before the window gets the event. A verb
that hands its event to a view skips all of that, and a bench that drives the app with it measures
an app that does not know a person is acting: the wheel verbs did so until 2026-12, and a hover card
stayed up through every wheel event of a scroll run and was laid out again on each (10 to 17 ms an
event against 1.5 ms). A verb for a bench enters where a real event does; the table says which do.
A new verb that synthesizes input gets a row here.

| Verb | Its event | Enters at | App `sendEvent` | Local monitors | Dispatch context | Hover cards' monitor |
| --- | --- | --- | --- | --- | --- | --- |
| `debug.sidebar_wheel` | a scroll per `count`, addressed to the window (`SyntheticInput.send`) | `NSApp.sendEvent`, before the reply (`routes: ["app"]`) | yes | yes | yes | yes |
| `debug.mouse` `scroll`, also with `target: page` | one scroll, addressed to the window or the page window | `NSApp.sendEvent`, before the reply | yes | yes | yes | yes |
| `perf.drive.scroll` | a scroll per display tick, addressed to the key or main window | `NSApp.sendEvent` | yes | yes | yes | yes |
| `debug.mouse` `click`, `double_click`, `down`, `up`, `drag`, `move` | mouse events, posted | the app's event queue, after the reply | yes | yes | yes | yes |
| `debug.key` with `sequence`, `perf.drive.keys` | key events, posted | the app's event queue, after the reply | yes | yes | yes | yes |
| `debug.key` (one key), and through it `debug.action_stages` with `key`, `debug.new_tab` with `text`, `debug.view_key` | one key-down, routed by the verb as AppKit routes a key (key router, key equivalents, main menu, responder chain) | the key window: `NSApp.sendEvent`. Any other window (an app that is never activated has no key window, and AppKit gives a key to no other): the verb's own routing, with the application marked as handling an event | key window only | key window only; the agent panes' gesture monitors always | yes | key window only |
| `debug.mouse` `hover`, `leave`; `debug.pointer_hover`, `debug.pointer_sweep`, `debug.hover_sweep` | enter, move and exit, for the views that track the pointer | those views' handlers (AppKit sends no tracking events for a pointer that does not move) | no | no | no | not an event it watches |
| `debug.mouse` click with `target: page` | a press and a release | the page view's `mouseDown` and `mouseUp` | no | no | no | no |
| `debug.action_stages` with `run`, `action.run` | none: the action registry runs the action | not input: the app sees an agent's action | no | no | no | no |
| `debug.burst`, `perf.input_latency` | none: they record the input that arrives | | | | | |
| One view's proof: `debug.agent_pane` click with `path: view`, `debug.agent_cursor.click_tag`, `debug.omnibar_mouse`, `debug.page` click and drag, `debug.chief_pet`, `debug.home.drive`, the tab strip's drag proof | mouse events, or none (the view's own method) | that view's handlers, or its window's `sendEvent` | no | no | no | no |

Before 2026-12 `debug.sidebar_wheel` called the view's `scrollWheel`, `debug.mouse` `scroll` called
the layout's scroll handler and then the view (inside the dispatch context, past the application and
every monitor), and `perf.drive.scroll` called the window's `sendEvent`: a number measured with them
before then is of an app that was not told about the scroll.

A scroll made in the process names no window (`NSEvent(cgEvent:)` reads none from a synthesized
event) and carries a screen point, and `NSApplication.sendEvent` routes a scroll to the event's own
window. `SyntheticInput.send` writes the window, its number and the point in the window's
coordinates into the event, each only when the field has the layout this code knows, and says when
it could not: `debug.sidebar_wheel` then gives the event to the view under the point inside the
dispatch context and answers `routes: ["hit"]`, and `debug.mouse` answers an error, so no run takes
the short way unseen. A window that was never ordered in gets no scroll from the application.

`debug.key` for a window that is not key stays the verb's own routing: only the key window gets a key
from AppKit. A lane that needs every local monitor to see its keys plays them as a `sequence` with
`key_window`, which gives a window the keyboard first. In an app that is not active no window becomes
key, and the verb answers an error; `address_when_inactive: true` then addresses each key to that
window, and the keys pass the application and every monitor all the same.

## 5. Replay

`InputReplay.replay(entries)` starts each window's focus machine at its first checkpoint and each
terminal's attach machine at its journaled `start`, reduces every journaled event, and reports the
first divergence: a different recorded outcome (`outcome`), a checkpoint that disagrees with the
replayed state (`checkpoint`), or a step that breaks section 2.1-2.4 (`invariant`). Replaying a
desync report on a newer build shows whether the reducers still produce the recorded outcome.

`scripts/cmux-next/input-replay.py <report.json> --socket <path>` replays the report's key and
mouse entries into a tagged app through `debug.key` and `debug.mouse` and compares `debug.focus`
after each input with the next recorded digest. It is best effort: the live layout differs from
the recorded one unless the tagged app was prepared with the same topology.

## 6. Model-based fuzzing

`InputWorld` composes the real `FocusCoordinator` per window (its queue and echo suppression),
the real omnibar reducer per browser tab, a real `TerminalAttachMachine` per terminal view with
`AttachOracle`, and the `KeyRouter` tier rules, around a simulated daemon tree and AppKit:
first responders, key window, frame-deferred presentation, Chromium page windows, the palette,
sheets and the group editor. `SimWindow` follows `FocusEffectApplier`, `PaneController` and
`WorkspaceContentController` step by step; `InputWorld.setKey` follows AppKit's resign-then-become
order and the app's key notifications.

`FuzzAction` covers daemon tab/pane create, close and move; deltas and command responses
delivered in any order or rejected; user splits, new tabs, closes and moves; clicks in panes,
tabs, pages, the sidebar and fields; keyboard navigation, Cmd-L, find, Escape, Enter and typing;
CLI focus and (stale) tab selection; key window and app activation changes; the palette,
sheets and the group editor; workspace switches; drags with every outcome; browser focus mode;
frames; and attach opens, failures, replays, overflows, late opens and ends. Parameters are
indices resolved at run time, so any subsequence is a valid run: a failure is shrunk by delta
debugging to a minimal sequence that still breaks the same invariant.

CI (`swift test`) runs seeds 1-24, 500 steps each, alternating 1-3 windows and silent or reported
responder removal. Locally: `CMUX_NEXT_FUZZ_RUNS=1000 CMUX_NEXT_FUZZ_STEPS=1500 swift test --filter
InputModelFuzzTests/longRandomRun` (`CMUX_NEXT_FUZZ_SEED` picks the first seed). 1,000 seeds of
1,500 steps passed at landing.

## 7. Bugs the fuzzer found

B1-B9, B11 and B13b had tests in `InputBugRegressionTests`; the others name their suites in the table.
Commit 36f2381bf1a6 (2026-10-09) deleted that suite and most of the other tests the tables name. "Tests now", after the tables, says which tests still cover each bug.

| Id | Found as | Bug | Fix |
| --- | --- | --- | --- |
| B1 | W8, `cliSelectTab(stalePane)` | `selectTab` for a tab its pane no longer holds (stale CLI snapshot, a moved tab) emitted `select`; the pane showed a tab it does not hold (blank, or took the tab's view from its real pane). | The reducer selects only a tab the shown pane holds; panes the window does not show still remember the selection. |
| B2 | W7, click into a Chromium page / a sheet of another window | `WindowManager.active` fell back to the last key cmux window while a page window, sheet or panel of another window had the keys, and nothing republished the context: menus and Copy/Paste acted on the other window's terminal. | `active` resolves owned windows (sheet, child, panel) to their cmux window; the applier activates and republishes when an owned window becomes key. |
| B3 | W4, switch to an empty workspace | With no target (`.none`), Chromium focus stayed on the old page. | `.none` blurs the page, as `.emptyPane` did. |
| B4 | W5, open the group editor | The tab group editor bubble took the keys but the window had no overlay: content shortcuts and focus effects still targeted the pane below. | A key panel over the window other than the palette is a `.groupEditor` overlay until it resigns key. |
| B5 | W5/W7, click another window while the palette is open | The palette closed on resign key and then made its parent key again, taking the keys from the clicked window. | Closing because of a resign no longer re-keys the parent. |
| B6 | W1 and F4, drag cancel | A cancelled drag restored a text-field or sidebar target the applier cannot re-apply (model on the field, AppKit on the terminal), a chrome target on a tab that changed, and overrode a keyboard intent made during the drag. | Cancel restores the pane and pane-scoped targets only, chrome targets only on the same tab, and not after a keyboard, CLI or palette intent. The reducer also normalizes chrome targets (F4). |
| B7 | W1, click the sidebar or a Chromium page while the palette is open | The palette's close reached focus a run-loop turn late (an `Observations` loop), so the click that closed it was dropped as a report under an overlay; the window ended with no target. A Chromium page window made key by AppKit (not a click) was also taken as a user click. | The palette reports visibility synchronously before its key change; the palette's parent is the document window, never a page window; a page window becoming key without a mouse-down re-applies the model instead of retargeting. |
| B8 | F6 (the earlier stress test excused it) | `toggleBrowserFocusMode(tab:)` could name a tab the window does not show. | The reducer toggles only shown tabs. |
| B9 | live, a `CMUX_NEXT_NO_ACTIVATE=1` session (the model never opened the palette in an inactive app) | The palette panel is nonactivating; made key while the app was not active (a CLI request, a no-activate run) it took the system keyboard from the user's frontmost app, whose keystrokes then ran in cmux. | One rule for every key panel (palette, tab group editor, Page Info), `ActiveAppKeyPanel` in CmuxNextDesign: it takes the keys only while the app is active; otherwise it shows without them and closes when another window of the app takes the keys (a click or Cmd-Tab into the app). The palette gives the keys back only when it has them. The model opens the palette in an inactive app, and only the active app has a key window. |
| B11 | dogfood nxdog9 ("omnibar focus after opening browser is lost"), then W5 with `pageTakesKey(placed: false)` | A Chromium page window (`CefNSWindow`) that became key without a click matched no pane while it was not placed over its pane yet, so the applier told the coordinator nothing and the page kept the keys while the model targeted the new tab's omnibar. When it matched, the applier cleared the parent's first responder (the omnibar ended editing), and `blurChildWindowPage` re-keyed the parent only for a page it had focused itself. | A page window that takes the keys without a click, placed or not, reports `windowOrNone`; the coordinator re-applies its target and `blurChildWindowPage` takes the keys back from any page window of the window (never while the app is inactive). The parent's responder stays. Other owned windows over a page (extension popups) keep the B7 rule. |
| B12 | live on nxtbp, `action.run splitBrowserRight` then `debug.focus` | Split Browser opens the tab in the source pane and then moves it into the new split. The daemon reported the tab in the source pane first, the expectation landed there, and the move reset the source pane's address-bar target to content: the new pane never got the omnibar. | The expectation carries `awayFrom` (the source pane) and lands only in the new pane (`FocusReducerTests.splitBrowserFocusesTheNewPanesOmnibarAfterTheMove`). |
| B13 | dogfood nxdog13 ("after new browser, the address bar gets focus but then loses focus"); the user's desync reports (W5, page window key 53 ms after attach, `pendingFocus=false`) | CEF focuses a page after every navigation it starts: `ChromeBrowserHostImpl::Create` calls `OnSetFocus(FOCUS_SOURCE_NAVIGATION)` after a new browser's first load (`chrome://newtab/`), and every `LoadURL` does the same. The shim had no `CefFocusHandler`, so the request won and the fork's child-window `SetFocus` activated the page window, which took the keys from the omnibar. The applier journaled no `chromium-unchosen-key` for it, so the B11 give-back never ran. A no-activate app never becomes active, so no test saw it. | The shim's `CefFocusHandler::OnSetFocus` asks cmux (`cmux_shim_set_focus_request_handler`). Only cmux's own `SetFocus(true)` (`CEFTab.grantFocus`, used by `setFocused(true)` and `attach`) is allowed; every other request is refused and journaled as `content` `focus-refused source=<navigation\|system>` (`CEFFocusRequestTests`). Chrome's rule holds: a new tab's omnibar keeps focus until the user clicks the page. |
| B13b | nxdog13 desync reports 2 and 3: no `chromium-unchosen-key` record when the page window became key after attach; after a reactivation the record appeared but W5 stayed | `ChildWindowKeyRule` answered only for a key window whose parent is the cmux window. The fork's tracker hides and unparents a page whose parent view has no bounds or is hidden, and an activation then shows and keys it parentless, so the applier ignored it and `reclaimKeyFromPageWindow` skipped it. On reactivation AppKit re-keys the window that was key at deactivation, and a give-back inside that didBecomeKey does not hold. | A parentless Chromium page window counts as the active cmux window's own (decide and reclaim; inactive windows ignore it). After `didBecomeActive` the applier gives the keys back from a page window unless the target is a page or DevTools (`ChildWindowKeyRuleTests`, `InputBugRegressionTests.b13ParentlessPageWindowKeyAfterAttachNeverKeepsTheOmnibarKeys`). |
| B14 | Keyboard Shortcuts or Debug Settings in Chromium (the default engine since cmux pages follow `browser.defaultEngine`), type in the search field: nothing | A cmux page in Chromium shows in a child window, but the `.page` effect ran `blurChildWindowPage`, which takes the keys back from any page window, then made a view in that child window first responder of the parent. The keys stayed in the parent and reached no field. | A page whose `PageWebView` runs in Chromium takes the keys like a Chromium browser tab (`focusPage` with its CEF tab); a click into its window chooses it, and a reactivation leaves it the keys. The monitor counts it as a child-window page for W1, W5 and the chromium check, by its tab key (`ChromiumPageFocusInvariantTests`). |
| B15 | #24913: fuzz seed 21 on macOS 14.8.7 and 15.7.7, a 10 s main-thread stall inside `-[NSWindow makeKeyWindow]` (`_windowChangedKeyState` over the cmux window's tree) | Focusing a Chromium page made two key changes: `blurChildWindowPage` gave the keys to the cmux window (`reclaimKeyFromPageWindow`), then the grant gave them to the page window. Each change walks the whole view tree of the cmux window, with every parked workspace in it (hidden). A right-click on a tab also selected it while the menu was built, which focused the page inside the right-click. | One key change per focus request (`ChildPageFocus`): the old page blurs without a key change and the grant moves the keys to the new page window; the cmux window takes the keys back only when another window has them. Building the tab menu selects nothing (`ChildPageFocusKeyChangeTests`, `TabSelectionActionsTests.theTabMenuOfAnotherTabSelectsNothing`). Page focus with the cmux window key needs fork API 30 (`cmux_browser_set_embedder_active`). |

B10, found in dogfood (nxdog9), not by the fuzzer; tests in `PaletteInputStepTests` (deleted in 36f2381bf1a6):

| Id | Found as | Bug | Fix |
| --- | --- | --- | --- |
| B10 | Cmd-Shift-P, Rename Tab Group, a name, Return: the system beep, no rename | The palette closed and then ran the action, which resolved its target from the focus after the close; a handler that could not act (the selected tab is not in a group) called `refuse`, and the App's refusal observer beeps for every run without a capturing caller, so the reason went only to the log. Separately, a palette key with nothing to do (Return with no row, Backspace at the root, Tab with no Actions menu) was not consumed: the field editor ended editing or beeped, and later keys reached `noResponder(for:)`, the system beep. | Actions that ask for input target the objects captured when the palette opened (`PaletteSources.context`: tab, tab group, pane, screen, workspace, window). The palette runs closing and keep-open commands through `ActionRegistry.reportingRefusal`: a refusal does not beep, the palette opens again on the same page and shows the reason as the row's subtitle (`PaletteModel.notice`), and destructive actions still ask for confirmation (a capturing run refuses them). The palette consumes every key it maps. `debug.key` with `"target": "palette"` drives the panel and reports `palette_unhandled_key_downs` (key-downs that reached `noResponder(for:)`). |

B2, B4, B5, B7, B9 and B11 are wiring in `FocusEffectApplier`, `WindowManager` and `PaletteController`.
Their regression tests ran the fuzzer's minimal sequence through the model, which mirrored the
fixed wiring; the live monitor (W5, W7, W1) is what catches a regression there in dogfood.

### Tests now

Commit 36f2381bf1a6 (2026-10-09) deleted these tests that the tables name: `InputBugRegressionTests`
(B1-B9, B11, B13b, and F4), `FocusReducerTests` (B12), `CEFFocusRequestTests` (B13),
`ChildWindowKeyRuleTests` (B13b), `PaletteInputStepTests` (B10) and the fuzzer (`InputModelFuzzTests`,
`Tests/CmuxNextAppTests/InputModel/`). These tests exist now (added after it): `ChromiumPageFocusInvariantTests` (B14),
`ChildPageFocusKeyChangeTests` (B15) and `TabSelectionActionsTests.theTabMenuOfAnotherTabSelectsNothing` (B15).

The focus rules moved to Rust (`cmux-focus-core`). `focus_rules.rs` (in `cmux-tui/crates/cmux-layout-reducer-ffi/tests/`)
replays a corpus recorded from the Swift reducer: seeded random event sequences, each step checked for the
same state and effects (`the_rust_focus_rules_reproduce_every_recorded_swift_step`). Some steps hit a bug's
exact condition, so a reducer that brought the bug back would fail the replay; the table gives the counts.

| Bug | Covered now by |
| --- | --- |
| B1 | The corpus replay: 91 `selectTab` steps name a pane of the shown workspace that does not hold the tab, each recorded with no `select` effect; 90 name another workspace, 84 of which change `remembered`. |
| B2 | Only `WindowManager.owner(of:)` for a child window, which `active` uses (`MultiWindowInputRoutingTests.aKeyTypedInOneWindowNeverReachesAnother`, through `CrossWindowInputGuard`). No test checks `active` with a sheet, page window or panel as the key window, or the republish. |
| B3 | No test. |
| B4 | No test. |
| B5 | No test. |
| B6 | Part only: the corpus replay has 46 cancelled drags; in 4, an intent came during the drag and the cancel keeps the pane and target (the "not after an intent" rule). No step is known to check the text-field, sidebar or chrome-target parts. |
| B7 | Parts only: the decision for a page window that becomes key without a click (`focus_rules.rs` `a_child_window_that_becomes_key_is_decided_as_the_swift_rule_did`) and the synchronous palette report (`PaletteOverlayWindowTests.theOverlayGoesOnTheWindowThePaletteOpensOver`: the overlay is on the window right after `show` and gone right after `hide`). No test checks that the click that closes the palette is kept. |
| B8 | The corpus replay: 16 `toggleBrowserFocusMode(tab:)` steps name a tab no pane holds, each recorded with no change. |
| B9 | No test. |
| B10 | No test. |
| B11 | The decision only: `focus_rules.rs` `a_child_window_that_becomes_key_is_decided_as_the_swift_rule_did` checks the child-window rule for all 192 cases (3 parent kinds, 64 combinations of the other facts). A Chromium page window that becomes key without a click is `unchosenPage`, placed or not. `ChildPageFocusKeyChangeTests` checks the key change of `ChildPageFocus.reclaim`, which the give-back calls. No test checks that the applier gives the keys back. |
| B12 | The corpus replay: 4 `expect` steps name a tab that is already in their `awayFrom` pane, and each is recorded with the expectation still pending and no effects. No step replays Split Browser's move. `HomeDockOpensTests.aHomePlacementKeepsCreationInputPendingAfterTheCreateReply` checks an `awayFrom` expectation for a Home placement, not for Split Browser. |
| B13 | No test. |
| B13b | The rule only: the same `focus_rules.rs` test covers a parentless Chromium page window (`parent: none`): only the active cmux window takes it back. No test covers the give-back after `didBecomeActive`. |
| B14 | `ChromiumPageFocusInvariantTests` (the monitor counts a Chromium cmux page as a child-window page for W1, W5 and the chromium check). No test covers the `focusPage` path. |
| B15 | `ChildPageFocusKeyChangeTests` (one key change per focus request), `TabSelectionActionsTests.theTabMenuOfAnotherTabSelectsNothing`. |

## 8. Limits and follow-ups

- The model assumes Chromium's `SetFocus` does not make the page window key (the fork's
  "counts as active while the parent is key", browser.md). If the page window does become key,
  W5 in the live monitor reports it.
- Key-router decisions are not journaled yet; the app-wide key interception work
  (`KeyRouter.interceptKeyDown`) is the place to add a `route` record, then K1/K2 can be checked
  live per key-down.
- The omnibar rule F8 is checked in the model; the live monitor covers the responder side (W1).
- `debug.key` takes key names, not key codes; live replay maps journaled key codes of letters,
  digits and named keys only.
