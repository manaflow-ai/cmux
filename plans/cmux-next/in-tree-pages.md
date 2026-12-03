# In-tree Chromium pages

Status: off by default again (2026-12-02, a standby until the renderer-crash fix lands), behind a switch
(`browser.inTreePages` in Debug Settings, or `CMUX_IN_TREE_PAGES=1`, turns it on). Needs the cmux CEF fork's in-tree
API (`cmux_cef_api_version() >= 39`, manaflow-ai/cef `cmux/in-tree-pages`, `include/cef_cmux.h` "In-tree pages").

## What it is

Today a Chromium page is a child `NSWindow` of the cmux window (CmuxParentViewTracker), optionally drawn into the
window's layers by layer hosting (API 26), with resize sync (API 27), detached hosting (API 30) and the resize fence
(API 32/34). Overlays then need their own window above the pages (`OverlayHostPanel`), dividers need catcher panels
above the pages (`DividerMouseCatchers`), and focus moves between the cmux window and each page window.

In the in-tree mode the page's own view (`WebContentsViewCocoa` with Chromium's `RenderWidgetHostViewCocoa` inside) is
a subview of its pane (`CEFHostView` -> `CEFInTreePageView`) in the cmux window. The Chrome widget window stays
headless and its compositor is stopped. So:

1. **Pages.** `CEFInTreeHosting` calls `cmux_browser_set_in_tree_hosting(browser, container)` at the end of the
   run-loop turn after the page window exists, retries once at the next show, and after a second refusal hands the page
   back to layer hosting (`fellBack`; that tab's presentation is `.childWindow` again). The current content view is
   re-read each time with `cmux_browser_in_tree_content_view` (it changes with the renderer).
2. **Overlays.** `WindowOverlayHost` keeps every presenter's API. With the mode on its root
   (`OverlayHostPanel.root`, an `OverlayRootView`: planes, pane, window and modal containers) moves onto the top of the
   main window's content view (`WindowOverlayHost+InWindow.swift`). The mouse goes by AppKit's own hit test: the root
   answers only where an overlay takes the mouse (`acceptsMouse`). No mouse monitor, no `ignoresMouseEvents` switching,
   no `takeEventFromBelow`. A modal overlay takes the window's first responder through the window's gate; Tab cycles in
   it (`ShellWindow.selectNextKeyView`), its key equivalents go only to it (`ShellWindow.performKeyEquivalent`), Escape
   goes to it (`routeInWindowModalEscape`).
3. **Dividers.** `WindowOverlayLayer`'s placement follows the real windows: with no page child window on screen it is
   `.inWindow` and the catchers stay inactive. A page window that still shows (a page the fork refused twice) is
   served as with the mode off: the planes and the presented overlays go to the panel above it
   (`WindowOverlayHost.servesPageWindows` turns `usesWindowBackend` off for that window), the catchers turn on, and
   the window is counted once (`in_tree_guards.divider_catchers`) and named in `debug.layers`
   `retired_page_windows`. A scroll on a divider's grab strip goes to the pane on the pointer's side of the line
   (`DividerHandleView+Scroll.swift`).
4. **Focus.** The cmux window is always key. `ShellWindow.makeFirstResponder` adds one rule
   (`ShellWindow+InTreePages.swift`, `InTreePageFocus`). A view that is, or is inside, an `InTreePageContainer` may
   become first responder only:
   - while the window dispatches the person's input event aimed at that page (a press whose hit view is in the page,
     or a key while the page already holds the keys);
   - while the focus model applies a move to the page's pane (`focus.isApplying`);
   - in a routed move (`FocusRoute`, `routeInFlight`) naming that view;
   - inside cmux's own grant (`CEFInTreeHosting.grantFocus`, the browser's `SetFocus` call).

   Anything else (Chromium restoring focus, `window.focus()`, a tab activation) is refused and logged in the focus log
   like every refused move. Page views are found by container ancestry, never by class name.
5. **Frames.** A resized in-tree page joins the window's resize fence (`CEFResizeFences`, `cmux_browser_resize_fence`)
   (`CEFInTreeHosting.fenceTimeoutMs`): a resize of the window itself waits up to one display frame (`max(8 ms,
   refresh)`), a resize inside the window (a divider drag, a pane spring) at most half a frame, and a full screen
   transition not at all. On a miss the container shows the last frame pinned top-left and clipped (`contentsGravity =
   .topLeft`, `masksToBounds`).
6. **Keys.** Reserved shortcuts are decided in the window's `sendEvent` before the page sees them, as today. Chromium
   does not hand back an unhandled key equivalent in this mode, so `CEFRuntime.routeUnhandledKey` gives it to the main
   menu after the held-shortcut path; never through the window's `performKeyEquivalent` (that would loop to the page).
7. **Prompts.** Permission prompts, file choosers, downloads, passwords, extension prompts and JS dialogs anchor to
   the tab's `contentView` (in the cmux window in both modes), and cmux's CEF handlers take every one, so the fork's
   "page is invisible, cancel unless a handler takes it" rule does not drop them.

## The switch

`browser.inTreePages` (Debug Settings, section "Chromium In-Tree Pages"), `InTreePages`. Decided once at launch,
before the first window:

1. `CMUX_IN_TREE_PAGES=1|0` in the environment (benches and harnesses);
2. else `browser.inTreePages` in the build's `debug-tunables.json` (DEV and NIGHTLY: the Debug Settings switch);
3. else off.

Release and RC builds read no file and have no Debug Settings: only `CMUX_IN_TREE_PAGES=1` in the app's environment
turns the mode on there. There is no remote or in-app kill switch; changing the default is a release.

Nothing in-tree runs until Chromium loads and reports its support (`pending` in `debug.cef in_tree`). At CEF ready
the engine is checked (`CEFInTreeCalls.support`): with the shim symbols and fork API 39 the mode becomes active and
the overlays move into the windows (`InTreePages.engineResolved`); without them, or below fork API 39 (an engine
before cmux.58, and x86_64, which stays on an older engine), the mode stays inactive (`unsupported_fork: ...`), pages
stay child windows and overlays stay in the panel. So the switch on means on where the engine has the calls.

With the switch off every changed path takes today's branch: no in-tree call is made, overlays use the panel, the
divider catchers and cross-window guards run as before.

## Defaults chosen (2026-11-18, the default 2026-12-01)

- On everywhere (Aziz, 2026-12-01; until then off except dev builds tagged `in-tree-pages...`). The default change
  waits on Leo's word (TBD `in-tree-default`, cmux#72530) before it lands. OFF vs IN on one build is the Debug Settings switch (DEV, NIGHTLY) or `CMUX_IN_TREE_PAGES=0`, plus a relaunch.
- Off again (2026-12-02, a standby on Aziz's word): with in-tree pages on, a renderer crash takes the whole app down (a
  Chromium CHECK); with them off the crashed page shows Aw, Snap! and the app stays up. The default goes back on once
  the crash fix lands. Until then a harness that keeps the build's mode runs child-window pages; the perf cron's
  cef-resize part still asks for in-tree pages (`--in-tree=on`), and the harnesses that pin them off are unchanged.
- Applies at the next launch only: one process never mixes child-window and in-tree pages.
- The fence deadline is `max(8 ms, one refresh interval)` for the window's own resize and half a refresh interval for a
  resize inside the window (none in a full screen transition), overridable with the existing resize-fence timeout
  override (`CMUX_CEF_RESIZE_FENCE_MS`).
- Two refusals by the fork fall back to layer hosting for that page only.

## What the mode deletes or bypasses

| Path | With the mode on |
| --- | --- |
| Page child window (CmuxParentViewTracker frame sync) | headless, never on screen; the page view is in the pane |
| Layer hosting (API 26), detached hosting (API 30), resize sync (API 27) | not started for in-tree pages (`layerHosting` gets no fork) |
| `OverlayHostPanel` ordering, `reassertOrder`, `overlayWindow` placement | not used; overlays are views on the window |
| `takeEventFromBelow`, the overlay mouse monitor, `ignoresMouseEvents` routing | bypassed (counted if reached) |
| Modal `makeKey` of the panel, escape monitor | the window keeps key; first responder moves through the gate |
| `DividerMouseCatchers` panels | inactive while no page window shows; a page window that shows is served and counted |
| `ChildPageFocus` (page window key switching) | not called for `.inTree` pages (counted if reached) |
| `CrossWindowInputGuard` | bypassed; would-drop counted |
| `UnseenKeyboardGuard` page-window branch | never expected; counted if it fires for a view in a child window |

The code of every row is kept for the switch off.

## Census

- `debug.cef`: `in_tree` (`off`, `pending`, `on`, `unsupported_fork: <why>`), `tracker.in_tree_attaches`,
  `tracker.in_tree_refused`.
- `debug.layers` per window: `in_tree`, `page_views` (pane, `parked`, `parking`, frame, `rwhv_in_window`,
  `widget_drawing`; a view in no shown pane is parked by design and `parking` says where: `offscreen_parking` (the New
  Tab spare and other prewarmed or retiring pages, 100 000 pt off the content), `reserved_workspace` (the next Cmd-N's
  workspace, prewarmed off the content), `parked_workspace` (a recent workspace kept mounted, hidden), `hidden` (a
  background tab); `unplaced` is a defect), `retired_page_windows` (page child windows that showed; must stay empty),
  `widget_drawing` (pages whose headless widget still draws; must be 0); per browser `presentation: "in_tree"`,
  `rwhv_in_window`, `widget_drawing`. With the mode on `reorders` and `divider_catcher_updates` stay flat and
  `child_window_violations` stays empty.
- `debug.focus.in_tree`: `status`, `gate_allowed`, `gate_refused`, `gate_last_refusal`, `in_tree_guards`
  (`child_page_focus`, `cross_window_input`, `unseen_keyboard_page_window`, `take_event_from_below`,
  `divider_catchers`; each must stay 0).

## Harnesses

`cef-layer-verify.py --mode intree`, `cef-layer-ab.py --modes off,intree`, `cef-resize-sync-bench.py --modes
off,intree`, `overlay-live-check.py --in-tree on|off`, `split-resize-bench.py --in-tree on|off`, and the perf cron's
cef-resize part (`cef-resize-cron.py`, whose `--in-tree` is on unless a caller names another mode, so on every cron
route; its window-resize commit rows are budgeted at the in-tree fence's one-frame cap). Each sets the switch
through `CMUX_IN_TREE_PAGES` (and the tunables file where it writes one), reads `debug.cef in_tree` back, refuses a
run whose app reports another mode, and records both in its JSON (`scripts/cmux-next/in_tree_mode.py`).

Harnesses that drive a page's own window (`debug.key` or `debug.mouse` scroll with `target: page`, `debug.key
key_window: page`, `perf.drive.keys`, `debug.first_click make_key: page`, `child_windows`, the `debug.motion` page
sampler, a plane in the overlay panel) launch with `CMUX_IN_TREE_PAGES=0` on the path that needs
it and stop when the app reports in-tree pages active (or does not answer); an engine without the calls
(`unsupported_fork`) counts as off. The media tours that key a page (`scripts/cmux-next/media/tours/`: composer-status-dot,
image-copy-menu, key-style-vim-newtab, new-tab-resume, new-tab-return-navigates, new-tab-slash-menu) set it in their
`env`, which `tour.py` honors; `cmux-ci capture --state tour:NAME` (cmuxterm-hq build-fleet/pr-capture) does not pass a
tour's `env` to its launch yet, so captured there these tours launch in the build's mode: with the default off they
keep child-window pages, and with in-tree pages on they fail their page keys. They drop that pin once those routes have
in-tree forms (the page click has one).

Swift suites that test the child-window path (page child windows, divider catchers, the overlay panel and the dialogs
and toasts on it) carry `.inTreePagesOff`, and suites that set the switch in their bodies carry `.inTreePagesHeld`
(`Tests/CmuxNextTestSupport/PinnedSwitch.swift`). Pinned tests share one slot and run in parallel with the mode off; a
held test takes the slot alone, so a test that turns the mode on never runs beside one that needs it off.

## Left for the mode as the default

- In-tree routes for `debug.key {"target":"page"}`, `debug.key {"key_window":"page"}`, `debug.mouse
  {"action":"scroll","target":"page"}` and `perf.drive.keys` (PerfKeyDriver types only into a key window with a
  parent), then the harnesses above (typing-frame-bench's agentpane, update-harness idle_e2e, chats-felt-fleet's key
  drive, burst-bench's Chromium rows, held-new-tab's letter cases, browser-focus-mode-toggle-live's `--key-window
  page` among them) measure in-tree pages. Until then the perf cron's typing-load part (typing-frame-bench agentpane)
  and chat-size part (chat-size-ratio) keep measuring child-window pages; while the default is off those are the
  pages people get, and cef-resize's in-tree rows are not. Until then too the capture states
  `scripts/cmux-next/media/states/browser-shortcuts-{cmd-b,focus-mode,in-focus-mode}.json` and the six media tours
  above, captured with `cmux-ci capture --state tour:NAME`, fail their page keys on an in-tree build (`cmux-ci capture`
  passes no in-tree pin to them: cmuxterm-hq pr-capture does not carry a tour's `env`), so they wait on these routes
  or on pr-capture passing a tour's `env`.
- The `debug.motion` page sampler (`CEFHostView+MotionSample`) reads a page's child window or layer-hosted root only.
  With it reading the in-tree page view (its width and screen x), the frame-pacing golden run
  (`scripts/ci/frame-pacing/golden.sh`: a run that drives browser_resize or split_resize, every full run, launches with
  `CMUX_IN_TREE_PAGES=0`; its mode is in `in-tree.json`) drops its pin and those Chromium gestures measure the
  default. A run of motion_frames alone (`GOLDEN_ONLY=motion_frames`) already keeps the build's mode.
- `InTreePages.shared` out of a static: one instance made in AppServices and passed to the overlay host factory, the
  browser, the layout and the responder gate (the removal named by arch exception `47146-in-tree-singletons`, whose
  trigger was this default).
- The child-window paths the mode bypasses (overlay panel, divider catchers, cross-window guards) stay for engines
  without the calls (before fork API 39, x86_64) until every engine has them.

## Tests

- `CmuxNextDesignTests/InTreeOverlayTests`: dialogs and toasts on the window with no panel, the window's own hit test
  reaching every card control, a dimming dialog taking every click, the pane taking clicks beside a toast, nothing
  taken from below, the modal taking the window's first responder, the mode off keeping the panel.
- `CmuxNextDesignTests/InTreePageFocusTests`: the focus rule with a fake page (refuse self-focus, allow click, route,
  focus-model and grant), container ancestry, the switch's precedence, an engine without the calls.
- `CmuxNextAppTests/DividerHandleScrollTests`: a scroll on the strip reaches the pane on the pointer's side; mode off
  unchanged.
