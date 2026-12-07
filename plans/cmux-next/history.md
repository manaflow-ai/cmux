# cmux next: history (pages, locations, layout, closed items, commands, agent sessions)

Written 2026-09-30 for the user request "we need forward and back history
stuff … redesign history from first principles … default keyboard shortcuts
should be for navigating history in browser tabs/panes, we need bespoke
shortcut for it. cmd shift p action too. and cmux://history type page too.
think about layout history, agent session id history (via hooks), browser
history". Branch `feat-cmux-next-history`.

## 1. What "history" means here

History answers three questions, and each needs a different mechanism:

| Question | Mechanism | Model |
| --- | --- | --- |
| "Take me back" (one step) | Back / Forward | a cursor in an ordered list |
| "What did I do?" (browse) | the history page, the palette, `cmux history list` | a merged, filtered, grouped timeline |
| "Bring it back" (undo a loss) | Reopen, Resume, Undo Layout | a typed entry that knows how to restore itself |

The old app mixed them: one "focus history" list tried to be all three, and
browser history lived only in the engine. cmux-next keeps **one logical
journal of typed entries**, but every entry kind has exactly one owner, and
the owner is the process that knows the fact first. The app never keeps a
second writable copy (architecture.md 1). The history UI is a read-side
merge over the owners, like the daemon's own read models over its session
journal (cmux-tui/spec/session-journal.md).

## 2. Entry kinds and owners

| Kind | Fact | Owner (writes) | Store | Retention | Restore action |
| --- | --- | --- | --- | --- | --- |
| `page` | a finished main-frame navigation: URL, title, time, browser profile, tab | the daemon history module `cmux-history` (R62, decided 2026-10-04; react-pages.md 2.2); the app reports each visit with `cmux.history.visit.record` | per browser profile, SQLite in the daemon state dir (until H3 lands: app-local `BrowserProfiles/<profile>/History.sqlite`) | 90 days, at most 100,000 visits per profile | Open (current tab, new tab) |
| `location` | where the user was: window, space, machine, workspace, screen, pane, tab (the "where was I" trail) | the app, from each window's settled focus, reported with `history.trail.record` | the daemon (only writer) in the home session personal projection `history.locations` (cx-hnmbt.12; adopts the older `history.trail`) | 200 entries | Go Back / Go Forward, Go To |
| `closed` | a closed tab, screen or workspace with what reopens it (kind, pane, index, cwd, URL, engine, terminal id) | the app observes the daemon trees (a tab gone while its workspace lives); later the daemon (`closed-history-v1`) | memory (25 tabs, 20 screens) | session of the app; terminals reopen live within the daemon's 30 s reap grace, else a new shell in the same directory; Remove and Clear delete the closed group for good (`closed.delete` through `history.entries.remove` / `history.clear`, cx-gzh.30) | Reopen |
| `layout` | a structural layout change on a screen (split, column resize, swap, zoom, tab move) | the daemon (`layout-undo-v1`, 32 entries per screen, memory) | daemon | daemon lifetime | Undo Layout Change |
| `command` | a finished shell command: command line, cwd, exit status, start, duration, terminal | the daemon (it parses OSC 133 prompt marks for every terminal, with or without the app) | the daemon's workspace registry, table `terminal_commands` (capability `terminal-command-history-v1`), never the append-only journal | `history.commandRetentionDays` (default 30, user decision 2026-10-01); Remove and Clear delete rows in the daemon | Run Again (new tab, same machine and cwd), Copy |
| `agent` | an agent session: provider (Claude Code, Codex, …), session id, cwd, terminal, workspace, started, last activity, ended | the daemon (hook ingress, `agent.session.*` / `agent.turn.*` journal kinds, `session-journal-v1`) | the session journal | the journal's retention | Resume (`claude --resume <id>`, `codex resume <id>`) in a new tab on the same machine and cwd |

Why these owners:

- Page visits move to the daemon history module (R62, decided 2026-10-04,
  react-pages.md 2.2): the CLI, MCP and TUI read page history with no app
  running. The module keeps its own SQLite file per profile, so the 1 MiB
  projection limit does not apply. The browser in the app still observes
  each navigation first and reports it with `cmux.history.visit.record`. The
  engines stay the source of each tab's own back/forward list (with scroll
  and form state).
- The location trail is personal state (data-model.md 1.2c): two Macs that
  attach to one build box keep separate trails. A projection survives app
  relaunch and daemon restart and costs no daemon change.
- Commands and agent sessions are machine facts. They happen on the machine
  whose daemon runs the terminal, also when no app is attached (a TUI or
  phone client, or the app quit with terminals kept). The session journal
  already stores agent hook events durably with their terminal, tab, pane and
  workspace subjects, so agent history needs no new daemon state. The app
  reads each connected session's journal and merges the results.

## 3. Identity, federation, privacy

- Every entry id is qualified: `<session>:<kind>:<id>` (data-model.md 1.3;
  the home session may omit its prefix). A trail entry stores the qualified
  workspace key, pane id and tab id plus the last title, so the history page
  can name a location whose machine is offline.
- An entry on a machine that is not connected shows greyed with the machine
  name. Go Back skips it (it cannot focus it) but keeps it; the entry comes
  back when the machine reconnects.
- Incognito windows (REWRITE.md round 4) record nothing durable: no page
  visits, no trail entries in the projection. Their trail entries live in
  memory only and go when the window closes. The daemon still journals agent
  and command events of their terminals (the daemon does not know about
  incognito); the app hides entries whose workspace belongs to an incognito
  window while it is open.
- No typed text: the trail stores ids and titles, never terminal input or
  form data. A command line is the one exception and is opt-in
  (`history.terminalCommands`, default off): the daemon keeps it for
  trusted local clients only (Unix socket, never WebSocket or relays),
  capped at 1 KiB, never records commands typed at a password prompt (no
  OSC 133 `C` mark is emitted there), and deletes it after
  `history.commandRetentionDays` (default 30).
- Clear history (palette, page, CLI) works per kind and time range: last
  hour, today, 7 days, 4 weeks, all. Pages clear per browser profile (the
  profile of the focused tab, or all profiles). Commands are deleted in the
  daemon (`delete-terminal-commands`, SQLite secure delete), and turning
  recording off offers Delete Existing History. The daemon journal is
  append-only by contract ("size pressure cannot silently delete history"),
  so clearing agent sessions writes a per-session tombstone time into the
  personal projection `history.hidden`; the app hides older entries. Real
  deletion of journal records is `session delete` or the journal's
  export-and-forget policy, which stays a daemon operation.

## 4. Two navigation axes

Browsers and editors disagree about Back because they answer different
questions. cmux has both, on separate keys.

### 4.1 Page history (per browser tab)

The engine's back/forward list of one tab. Defaults, all tier 2
(content: only when a page, its address bar or find bar has the keyboard):

| Action | Default |
| --- | --- |
| `browserBack` | Cmd-[ |
| `browserForward` | Cmd-] |

Browsers also map Cmd-Left / Cmd-Right to Back / Forward. The registry has one
default chord per action, so those stay with the page (and the Simulator's
rotate actions) until descriptors take alias chords; a user can bind them.

The toolbar Back and Forward buttons open a menu of that tab's entries on
long press or right-click. WebKit lists `backForwardList`; Chromium
needs a fork call for the entry list and go-to-index (`cmux_tab_navigation_entries`,
`cmux_tab_go_to_entry`, next fork API). Until then a Chromium tab's menu lists
the tab's recorded visits and goes back step by step.

### 4.2 Location history (global, "where was I")

A jumplist: an ordered list of
locations across panes, tabs, workspaces, screens, windows and machines with
one cursor.

| Action (id kept as the cmux.json key) | Title | Default | Tier |
| --- | --- | --- | --- |
| `focusHistoryBack` | Go Back | Opt-Cmd-, | 1 (navigation) |
| `focusHistoryForward` | Go Forward | Opt-Cmd-. | 1 |
| `focusHistoryLast` | Go to Last Location | none | 1 |
| `focusHistoryBackSession` | Go Back One Session | none | 1 (4.2d) |
| `recentlyFocused` | Location History… | none | palette page |

Chord choice (history; superseded 2026-12-04). Go Back / Go Forward first took Ctrl-- and
Ctrl-Shift-- (the VS Code navigation pair); Lawrence removed them on 2026-12-04 ("global focus
history back and forth should not have ctrl +/- shortcuts"), so those keys reach the focused
terminal, page or field everywhere. The original rationale: Ctrl-- and Ctrl-Shift-- followed the
VS Code navigation pair, while Ctrl-Cmd arrows remained available for pane resize. Both keys ran
everywhere except a focused terminal (`when: surfaceKind != terminal`,
KeyBindingDefaults.yieldsToTerminal), so Ctrl-_ (readline/emacs undo) and Ctrl--
reach terminal programs (PANE-FOCUS-RESIZE-KEYS-AND-GHOSTTY-KEYBINDS amendment 3). Checked against macOS,
the standard browser chords, cmux's workspace keys, and Ghostty's split resize
bindings. Rejected: Cmd-[ / Cmd-] (page history), Ctrl-Cmd-[ / ] (workspaces),
and Ctrl-Opt-arrows (Rectangle's defaults).

Go Back / Go Forward's own keys are Opt-Cmd-, / Opt-Cmd-. in every pane (Lawrence
2026-11-07). Cmd-[ / Cmd-] are never Go Back / Go Forward (Lawrence 2026-12-02: "get rid
of cmd[] shortcuts for navigating history, only allow cmd opt <>"); Opt-Cmd-[ / ] are
Previous / Next Space, so they are not history keys either.

Cmd-[ / Cmd-] act only in a browser context (user 2026-09-30, "consistency is most
important for keyboard shortcuts"). In a terminal, on a page with its own history
(4.2b) or any other context they do nothing: cmux consumes them, so neither Ghostty's
`super+[` keybind nor the shell gets them (focus.md section 5).

Rules:

1. A location is `(window, workspace, pane, tab)` plus the machine and space it
   belongs to. A page navigation inside one tab is not a new location (that is
   4.1). A focus change inside the same tab (address bar, find bar, DevTools)
   is not one either.
2. Recording: after a window's focus coordinator settles, if its resolved
   location differs from the trail's current entry, the app appends it. Any
   source counts (mouse, keyboard, palette, CLI, notification jump, drag
   drop), because the point is to return from a jump, and jumps come from
   everywhere. Only the key window (else the last active one) records, so a
   CLI change in a background window records only when it brings that window
   forward.
3. Coalescing: when the current entry was entered less than 750 ms before the
   next one, the next one replaces it. Holding Ctrl-Tab across ten tabs, or
   stepping through workspaces, records only where the user stopped. Times
   come from the event, so the rule is pure and needs no timer.
4. Duplicates: appending a location that equals the entry before the current
   one keeps both (A B A is a real path), but the list never holds the same
   location twice in a row.
5. Go Back moves the cursor to the newest older entry that can be focused now
   (its tab exists on a connected machine, in a window that is not closed),
   skipping the others without dropping them. It focuses that location through
   the same path as a palette tab switch: the window is ordered front (made
   key only when the app is active), the space switches, the workspace, screen,
   pane and tab are selected. The focus change it causes is not recorded
   (the trail compares the settled location with the pending target and
   absorbs a match; any other settled location clears the pending target).
6. A new location recorded while the cursor is not at the end drops the
   entries after the cursor (browser semantics).
7. A closed tab's entries stay in the trail as dead entries until they age
   out. The history page lists them with Reopen when the closed-items log
   still holds the tab.
8. The trail is app-wide, not per window: Go Back may move to another window.
   Per-pane directional history
   (focus.md 4a) is separate and unchanged.
9. Persistence: the trail is written to the projection one second after the
   last change (one `DemandTimer`), with CAS; on launch it loads before the
   first focus is recorded. Incognito entries are never written.

Mouse: the side buttons (button 4 and 5) and the two-finger swipe follow the
same split, page history over a page and location history elsewhere. The side
buttons are built (`MouseSideButtons`): over a browser tab they walk its
history (`browserBack`'s command), anywhere else they run `focusHistoryBack` /
`focusHistoryForward`; a remote desktop in control mode keeps them for its
host.

The swipe over Chromium pages is Chromium's own (its history swiper, which
Chrome style runs through `ChromeRenderWidgetHostViewMacDelegate`): it starts
only when the renderer did not take the gesture (a scroller, a script carousel
or `overscroll-behavior-x` keeps it), draws Chrome's round arrow at the page's
edge, and navigates on release. cmux adds no swipe of its own there: a
second handler (`CEFSwipeNavigation` and its accent pill, removed 2026-11-11)
showed two arrows on every swipe and could navigate twice. It needs macOS's
"Swipe between pages". A gesture the layout takes (Command + scroll) never
reaches the page, so it never swipes. cmux pages swipe through
`PageSwipeForwarder` (webviews/src/swipeNavigation). Not built: the swipe over
WebKit pages.

### 4.2b One Back: page history first, then the trail (Leo 2026-10-06)

"I should be able to go back to New Tab after jumping into a chat." Back and
Forward have one model with two levels:

1. Page level. Each tab, and each top page (App Store, an app page), has a
   browser-like history of what it showed (`PageHistory`). These are
   navigations inside the tab:
   - App Store: Discover, Installed, a search, each opened listing.
   - New Tab: opening a chat from it (a recent chat, or a prompt sent from
     the location bar). Back shows New Tab again in the same tab; the chat
     keeps running and stays in Chats and Recents; Forward returns to it.
   - Settings: each section.
   A browser tab's page history is 4.1.
2. Trail level. When the shown page has no older (newer) entry, Back
   (Forward) walks the location trail (4.2, 4.2a), like VS Code's Go Back:
   a cross-tab or cross-workspace jump is history only at this level. On a
   top page at its first entry, Back returns to the workspace the window
   showed before the page.

Inside an agent chat there is no page history: scrolling and turns are not
navigations. Back leaves the chat to what the tab showed before it (New
Tab), else falls to the trail; with neither it is disabled.

Every entry point runs the same two actions, `focusHistoryBack` and
`focusHistoryForward`: the titlebar arrows, Opt-Cmd-, / Opt-Cmd-. (a browser
page keeps `browserBack` on Cmd-[), the
mouse side buttons and a swipe over a page, and a page's own crumb ("<
Discover"). The arrows are enabled exactly when one level has somewhere to
go, and re-read on every page navigation, focus settle and top page
switch. Nothing is shown when there is nowhere to go.

Adoption: App Store (this design's first adopter), then New Tab to chat and
Settings sections. The `surface` scope (4.2a) still walks only the focused
surface.

### 4.2a Scope of Back / Forward (R69, titlebar-area spec section 2)

Setting `navigation.historyScope` (Settings, cmux.json, palette, CLI, MCP like every setting):

| Value | Back / Forward walk | Mechanism |
| --- | --- | --- |
| `workspace` (default) | trail entries of the current workspace (same machine and workspace key as the current location) | a scope filter on the one trail |
| `window` | trail entries recorded in the current window, across its workspaces | the same filter on the entry's window id |
| `surface` | the focused surface's own list: a browser page walks its page history (`browserBack` / `browserForward`); a surface without a list does nothing | the actions delegate to the surface |

Rules:

1. One trail stays the single record (4.2 rules 1 to 9 unchanged). The scope only filters which
   entries Back, Forward, Go to Last Location, `canGoBack/Forward` and the entry list see; entries
   out of scope are kept, never dropped, and come back when the scope or the current workspace changes.
2. The filter is pure: `LocationTrail.back(isAvailable:)` gets `isAvailable && inScope(entry, current, scope)`.
   Property tests: an out-of-scope entry is never returned; changing scope never changes `entries`.
3. One pair of actions for every entry point: `focusHistoryBack` / `focusHistoryForward` (titlebar
   buttons, Opt-Cmd-, / Opt-Cmd-., palette, CLI `history back|forward`, MCP). No new bindings.
4. Long press or right-click on a titlebar button lists the in-scope entries before (Back) or after
   (Forward) the cursor, newest nearest, with title and workspace; choosing one runs
   `history.goTo {index}` (new action, same execution path as Back, origin user).
5. With `surface` scope and a browser page focused, the actions run the page's back/forward; the
   page's own entry menu (4.1) is the list.

### 4.2c What the right-click list shows (Leo 2026-10-18)

"being able to right click the forward and back buttons for history would be good ... clicking
between chats/workspaces as history is part of the situation ... there may be situations where
we want splits of history between browsers and agent sessions."

The R69 list (4.2a rule 4) showed only what Back walks, and a right-click with nothing in scope
did nothing. With the default workspace steps (`navigation.history.scope` `workspaces`) Back already walks
the whole window (`LocationTrailService.scope` is `.window`), so by default the list now always
opens and ends with Show All History; the Other Workspaces section adds rows only when steps are
finer and the scope is `workspace`. Back's walk is unchanged; only the list grows. Debug Settings `history.menuLayout`
(DEV and NIGHTLY; Release uses the default):

| Value | List |
| --- | --- |
| `scopeThenWindow` (default) | what Back walks, then an Other Workspaces section with this window's other places |
| `scope` | the R69 list as it was (nothing in scope: no menu) |
| `byKind` | this window's places split under Browser, Chats and Pages, Terminals |

Rules: nearest first; the added sections hold each place (tab on its machine) once, at its nearest
entry, at most 12 rows (`LocationTrail.menuSectionLimit`); every row runs `history.goTo {index}`;
the two new layouts end with Show All History (`history.show`) and always open. With the `surface`
scope the page's own entry menu (4.1) is the list. Agent chats are `content: other` locations, so
they share Chats and Pages with cmux pages until the trail records a chat kind.

### 4.2d Go Back One Session

Go Back One Session (`focusHistoryBackSession`, palette, Window menu, a shortcut the person sets) returns
to the agent chat the user was in before this one. It walks its own trail of agent chats
(`LocationTrailService.sessions`, a second `LocationTrail` in memory), not the location trail:

1. Every settled agent chat tab is a step, whatever `navigation.history.scope` says, so two chats
   in one workspace are two steps (the location trail keeps one entry per workspace by default).
   Terminals, browser pages and cmux pages are never steps.
2. Each press steps one chat further back, in any window or workspace; a chat whose tab closed or
   whose agent session ended is skipped and kept. Nowhere to go refuses quietly with "No earlier
   agent session to go back to".
3. The chat it focuses settles without a new step (the pending rule of 4.2 rule 5); opening
   another chat after going back drops the later steps, like Back.
4. Clear, Remove from History and the end of an incognito session clear it as they clear the
   location trail. It is not persisted: a relaunch starts it empty.

The walk is a row of the history actions table (`cmux-window-rules` `history::actions`,
direction `backSession`); the app binds what the table lists.

### 4.3 Existing actions mapped

| Old | New |
| --- | --- |
| `focusHistoryBack` / `Forward` "Focus Back/Forward", Cmd-[ / Cmd-], unbuilt | Go Back / Go Forward on the trail, Opt-Cmd-, / Opt-Cmd-. (Ctrl-- / Ctrl-Shift-- until 2026-12-04) |
| `focusHistoryLast` "Focus Last", unbuilt | Go to Last Location: toggles between the current and the previous entry (Alt-Tab for locations) |
| `recentlyFocused` "Recently Focused…", unbuilt | Location History… (palette page of the trail) |
| `recentlyClosed` "Recently Closed…", unavailable | Recently Closed… (palette page of the closed-items log) |
| `reopenClosedTab` Cmd-Shift-T | unchanged, reads the closed-items log |
| `palette.browserClearHistory`, unavailable | Clear Browser History (the focused tab's profile) |
| `workspace.selectLastUsed` Ctrl-Cmd-` | unchanged (workspace recency, not the trail) |

## 5. Surfaces

### 5.1 `cmux://history`

A built-in page shown in a browser tab. The app renders it natively (AppKit
host, SwiftUI list, colors from the tab's theme scope), not as HTML, so no web
page can script it, it opens instantly, and it needs no engine: it works in
fleet builds without Chromium. The tab record keeps the URL `cmux://history`
(frontend browser record), so the page survives relaunch.

- Open it with Show History (Cmd-Y, tier 2 in a page; and
  from the palette, menu and CLI in any context), by typing `cmux://history`
  in an address bar, or `cmux open cmux://history`. It opens in a new tab
  beside the focused tab, or selects the window's existing history tab. Typed
  into an address bar of a blank or New Tab page, it replaces that page.
- Layout: a search field (focused on open), filter chips (All, Pages,
  Locations, Commands, Agents, Closed), then entries grouped by day, each
  with icon, title, detail (URL, cwd, workspace, machine) and time. Group by
  day (default), workspace or machine.
- Actions: Return or double-click opens the entry (page: in this tab;
  location: Go To; command: Run Again; agent: Resume; closed: Reopen).
  Context menu: Open in New Tab, Reopen, Resume Agent Session, Copy URL,
  Copy Command, Copy Session ID, Remove from History, Remove All from This
  Site, Clear… (range menu).
- Navigating from the page to a web URL turns the tab into a real browser tab
  of the default engine.

### 5.2 Palette (Cmd-Shift-P)

Actions: Go Back, Go Forward, Go to Last Location, Show History, Search
History…, Location History…, Recently Closed…, Resume Agent Session…, Clear
History…, Clear Browser History, Undo Layout Change. Search History opens a
palette page over every entry kind (fuzzy, newest first for an empty query,
secondary actions per row as on the page). Resume Agent Session lists agent
sessions only; Recently Closed lists closed items only.

### 5.3 CLI

```
cmux history list [--kind page|location|closed|command|agent] [--limit N] [--json]
cmux history search <text> [--kind …] [--limit N] [--json]
cmux history back | forward
cmux history reopen [<entry id>]
cmux history resume <agent session id>
cmux history clear [--kind …] [--range hour|today|week|month|all]
```

`list` and `search` are the control method `history.list {kind?, text?,
limit?}` (read-only, answered from the history snapshot off the main actor).
The verbs are registry actions (`history.back` is `focusHistoryBack`'s
`cliName`), so the palette, menu and CLI run one handler.

### 5.4 Context menus

Tab: Reopen Closed Tab. Browser Back/Forward buttons: entry menus (4.1).
Workspace row: Location History for This Workspace. Terminal: Recent
Commands (this terminal), Resume Agent Session (this terminal).

## 6. Daemon work (cmux-tui, behind capabilities)

| Capability | Change | Status |
| --- | --- | --- |
| `session-journal-v1` | agent sessions: already journaled; the app reads `session.journal.subscribe {start:"beginning", follow:false, kinds:["agent.session.*"]}` on a short-lived connection, then re-reads from its cursor after each `agent-changed` event (event driven, no polling) | exists |
| `terminal-command-history-v1` | the daemon parses OSC 133 marks in the output it mirrors and stores `{id, terminal_id, command (≤ 1 KiB, Ghostty's input cells), cwd, exit_code, started_at_ms, duration_ms}` rows in the workspace registry; `set-terminal-command-history {enabled, retention_days}`, `list-terminal-commands {after_id, limit}`, `delete-terminal-commands {ids | started_since_ms | all}`; lists never return an expired row; the worker deletes expired rows at daemon start, on every store and retention change, and at the oldest row's expiry time (one deadline, no polling); commands still queued when recording is turned off are dropped, and a working directory over 4 KiB is not kept | implemented |
| `layout-undo-v1` | Undo Layout Change calls `undo-layout {pane}` and confirms when the daemon answers `confirmation_required` | exists |
| `closed-history-v1` | a daemon list of closed tabs and workspaces (so the TUI, the phone and a relaunched app can reopen them), and a close grace for workspaces like tabs have | proposed |

## 7. Implementation map

- `CmuxNextHistory` (new module, pure, no AppKit, no daemon): `HistoryEntry`
  and kinds, `LocationTrail` (the reducer of 4.2), `HistoryQuery` and
  `HistorySearch`, `HistoryDayGrouping`, `HistoryRange`, `AgentSessionFold`
  (journal records to sessions), `BrowserVisitLog` (SQLite, an actor off the
  main thread).
- App: `LocationTrailService` (records from `FocusCoordinator.settledObserver`,
  runs Go Back/Forward, persists), `HistoryService` (merges the owners into a
  snapshot for the page, the palette and `history.list`), `HistoryHandlers`
  (actions), `HistoryPageTab` (the `cmux://history` `BrowserTab`), palette
  pages through `PaletteSources`.

### 7.1 Page visit writer cutover (one writer at every step)

Page visits have exactly one writer. The steps, in order:

1. Today: the Swift writer `CmuxNextApp/History/BrowserVisitSink.swift`
   (into `BrowserVisitLog`, app-local `History.sqlite`) is the only writer.
   The `cmux-history` crate may build and test (H2), but nothing links it
   into the daemon, so it writes nothing.
2. H3, one landing: the daemon links the crate and serves
   `cmux.history/1`; in the same change the app stops `BrowserVisitSink`
   (no sink is made for a profile) and reports each visit with
   `cmux.history.visit.record` instead. The crate is then the only writer.
   An app whose daemon does not serve `cmux.history/1` keeps the Swift
   writer (and the daemon does not write), so the two never write the same
   profile.
3. After H3: delete `BrowserVisitSink` and `BrowserVisitLog` with the other
   Swift owners (react-pages.md 2.5, H3). The crate never goes live while
   the Swift writer still runs.

## 8. Not decided here

- Syncing page history between Macs: out of scope.
- A per-workspace trail filter as a second pair of keys: the palette's
  Location History for This Workspace covers it until dogfood asks.

## 9. Status (2026-10-01)

Built: the location trail with Go Back / Go Forward (then Ctrl-- / Ctrl-Shift--; Opt-Cmd-, / Opt-Cmd-. since 2026-11-07, the Ctrl keys gone 2026-12-04)
and its app wiring test; Cmd-[ / Cmd-] only in browser contexts, consumed
elsewhere (focus.md section 5); durable page visits per browser profile
(a reload of a tab its connection found already there, or of a tab this
process already made a page for, is not a visit; every tab created later
records its first visit); agent sessions from the session journal with
Resume; closed tabs, screens and workspaces; `cmux://history`; palette
pages (Search History, Location History, Recently Closed, Command History,
Resume Agent Session); `cmux history list|search` and the action verbs;
Clear History hides of agent journal entries persisted in
`history.hidden`, per kind; Back/Forward button entry menus (right-click, long press) for WebKit,
and for Chromium from fork API 14.

Terminal command history (user decisions 2026-09-30: off by default;
2026-10-01: 30 days and real delete): cmux-tui
`terminal-command-history-v1` (deletable registry rows with a retention;
the earlier `terminal-command-journal-v1` journal records are no longer
written, and `cmux_shell` stays a reserved journal producer id) and the app
settings `history.terminalCommands` and `history.commandRetentionDays`.
Remove and Clear delete in the daemon; turning recording off offers Delete
Existing History. The capability is in the app's `optional` list; builds
bundle the same-tree daemon, which serves it. Closed-tab records for Reopen
Closed Tab are separate state (the workspace store's closed history), not
touched by command deletion.

Open gaps (2026-10-09, orphan audit lane A): command lines that dev builds
journaled under `terminal-command-journal-v1` (kind `shell.command.finished`)
stay in those journals; only `session delete` or the journal's
export-and-forget policy removes them. The `cmux-history` crate's
`TerminalCommandFold` still folds that journal kind; the daemon history module
(H3) must read the `terminal_commands` rows (`list-terminal-commands`) instead
when it wires commands into the merged read model.

Not built: the swipe outside Chromium pages; a daemon list of
closed workspaces (`closed-history-v1`; the app lists what it saw close).
