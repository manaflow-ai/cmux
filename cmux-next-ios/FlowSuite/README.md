# iOS flow suite

The iOS flows that have broken before, each tied to the tests that prove it and the source paths
that can break it. A gate reads `flows.json` and `flows/` through `select_flows.py` and runs only the flows a pull
request can affect, on the PR merged into today's base.

Sources, with credit: Aziz's iOS testing notes in cmuxterm-hq (the parallel-simulator section of
`skills/ios/ios-dogfood/SKILL.md`, and the iOS checks in `docs/ios/app-store-readiness.md`) moved
here as runnable checks, and the iOS regressions of November 2026 (the table below).
`CHECKLIST.md` holds the steps that still need a person, with the reason for each.

## Run it

```bash
python3 -I cmux-next-ios/FlowSuite/select_flows.py --base origin/feat-cmux-next --head HEAD
python3 -I cmux-next-ios/FlowSuite/select_flows.py --base origin/feat-cmux-next --sim-args --shards 2
python3 -I cmux-next-ios/FlowSuite/test_select_flows.py      # includes --check
```

Each `--sim-args` line is the arguments for one simulator run. `scripts/ci/ios-sim-run` takes `cmux-ci run`'s
flags, runs the step on a warm ios-live slot (no fleet queue) and falls back to the fleet when no slot is free:

```bash
scripts/ci/ios-sim-run --ref SHA --key NAME-SHA \
  --arg test --arg only=A,B --arg ui=C,D --artifact artifacts/ios-sim/evidence.zip
```

`cmux-next-ios/FlowSuite/tagged-sim.sh create TAG` gives a local run its own simulator (Aziz's
rule: one simulator per tag, addressed by UDID, deleted at the end).

## Verify before a PR: `cmux ios verify`

```bash
cmux ios verify                  # the checked-out branch's PR (or: --pr N)
cmux ios verify --plan           # the selection and steps, nothing run
```

`scripts/ci/ios_verify.py` does the following:

1. Merges the moved base into the head and pushes, so a merge combination (rows 4, 5 and 7) breaks here.
2. Selects the flows with `select_flows.py`.
3. Runs two shards in parallel with automatic placement on the simulator fleet. `--workers` or
   `CMUX_IOS_VERIFY_WORKERS` opts into named worker hints and one shard per worker; `--pin-strict` requires
   explicit workers. Each shard is `test only= ui= video` with a slim simulator, cached DerivedData and the FFI
   cache. A flow marked `"pair_e2e": true` adds `pair-e2e`: a tagged DEBUG Mac pairs, drops and reconnects. The
   flows' `scripts` run too.
4. Diffs the screenshots against the newest passing proof merged into the base.
5. Posts the proof record (`ci/proof-record/`) and reruns the `cmux/ios-fast` gate, which needs a passing record
   at the PR's current head. `vars.CI_IOS_VERIFY_PROOF=0` turns that requirement off.

A flow's macOS `swift` tests are named as delegated to pr pipeline's mac job.

## flows.json and flows/

```json
{"version": 1,
 "compile": {"paths": ["cmux-next-ios/**", ...], "swift_roots": [...], "cargo_roots": [...],
             "ignore": ["cmux-next-ios/**/*.md", ...], "scripts": ["cargo check ... -p cmux-mobile-link"]},
 "flows": [{"id": "terminal-first-attach", "title": "...", "source": ["regression:1"],
            "kit": ["CmuxMobileLiveTests/AttachWaitsForTheLinkTests"], "ui": ["TerminalAttachFirstFrameUITests"],
            "swift": [{"package": "Packages/...", "filter": "SuiteName"}], "scripts": ["..."],
            "paths": ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/**", ...],
            "smoke": false, "build_for_testing": false}]}
```

New flows go in `flows/<id>.json`, one flow object per file (the same fields as a `flows` entry). The `flows` array
in `flows.json` is frozen: its flows stay there and are edited in place. Folder flows run after the array, in
filename order, so parallel PRs that add flows do not edit the same lines.

- A change is iOS-affecting when a changed file, after `compile.ignore`, matches a compile glob or a
  flow's `paths`. Compile globs are `compile.paths` plus every Swift package and Rust crate the app
  links, followed from `project.yml`, `Package.swift` and `Cargo.toml` path dependencies
  (`--print-compile-paths`), so shared code (Rust core, protocol, tailnet, auth) counts.
- Selected: smoke flows, flows whose `paths` match, and `build_for_testing` flows when compile matched.
  An iOS file that no flow names runs smoke plus the compile check.
- `kit` is `-only-testing` (`TARGET/Suite`) for the kit tests, `ui` is a `CmuxMobileAppUITests`
  class, `swift` is `swift test --package-path P --filter F` on macOS, `scripts` run from the repo root.
- Globs: `**` crosses directories, `*` does not.
- `--check` fails when a named suite, package or path no longer exists, a regression row has no flow, two
  flows share an id, or a `flows/` file is not named `<id>.json`.
  When you rename a suite, update its flow in the same PR.
- Add a flow when an iOS regression ships: a `flows/<id>.json` whose `source` gets `regression:N`, and a row below.

## Regressions this suite covers

Full rows (why each was not caught, evidence): [REGRESSIONS-2026-11.md](REGRESSIONS-2026-11.md).

| Row | What broke | Root PR | Fix | Flow | Catching test | Would `cmux ios verify` have caught it |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Terminal stuck on its skeleton at first attach | cmux#53596 | cmux#56970 | terminal-first-attach | AttachWaitsForTheLinkTests, TerminalAttachFirstFrameUITests | yes |
| 2 | Key row floats over terminal text when the keyboard shows or hides | cmux#53325 | cmux#56673, cmux#56712 (Aziz); 2026-11-28 Aziz undid #53325 and #56673, the row shows keyboard up or down again | terminal-key-row-layout | TerminalDockVisibilityTests, TerminalComposerDockUITests, TerminalDockInsetUITests | yes |
| 3 | Workspace row stays highlighted after going back | cmux#53590 | cmux#56970, then no fill at all once the finger is up (Aziz, 2026-12-03: no highlight after-effect) | workspace-row-selection-clears | WorkspaceRowNoHighlightUITests | yes |
| 4 | App and kit tests stop compiling (7 cross-PR breaks) | several | cmux#55399 | compile-app-and-tests | build-for-testing on the merged tree | yes, base merged first |
| 5 | UITests target, CmuxMobileLive and mobile-link Rust stop building | cmux#53596, #53746, #50638 x #54075 | cmux#55664, #55655 | compile-app-and-tests | build-for-testing, `cargo check -p cmux-mobile-link` | yes, base merged first |
| 6 | Crash when a portrait request is refused | cmux#52610 | cmux#53529 | screen-share-portrait-refused | ScreenSharingOrientationTests | yes |
| 7 | CmuxMobileShellTests stop compiling | cmux#51849 x #48532 | cmux#53217 | compile-app-and-tests | build-for-testing | yes, base merged first |
| 8 | Composer Paste key invisible, glass lost | cmux#48749 | cmux#53471, #56712 | terminal-composer-bar | TerminalComposerBarUITests | yes |
| 9 | Pairing fails with "Mac's identity changed" | cmux#13742 | cmux#57771 | pairing-mac-identity | MobileHostMacIdentityKeychainTests (macOS package) | yes by path; swift test in pr pipeline / mac, plus pair-e2e |
| 10 | Empty state says "Macs asleep" when cmux is not connected | pre-rename copy; cmux#53806 fixed one branch | cmux#60142 (carries #57792) | workspaces-empty-state | WorkspaceInboxTests, OfflineWorkspaceAlertUITests; plus the copy test from cmux#60142 | yes |
| 11 | A Mac with no workspaces shows Loading forever; the route flaps | | cmux#59945 (carries #57410) | workspaces-empty-mac-loads | WorkspaceInboxTests, NetworkPathFilterTests | yes by path (no replayable root) |
| 12 | ChatMacLookUITests red after cmux#57773 | cmux#57773 | | chat-mac-look | ChatMacLookUITests | yes |
| 13 | Full-screen app's header goes off screen with the keyboard up (PR audit) | cmux#41895 | cmux#42760, #43454 | terminal-keyboard-fullscreen-app | TerminalKeyboardNoResizeUITests | yes |
| 14 | Mac's terminal keeps the phone's size after background or lock (PR audit) | cmux#41902 | cmux#42192 | terminal-size-claim-release | TerminalSizeClaimDebounceTests | yes |
| 15 | App stops compiling: LocalLinkBrowser captured var (PR audit) | cmux#53717 | cmux#55156 | compile-app-and-tests | build-for-testing | yes |
| 16 | Slow chat history never shows "Loading chat…" (PR audit) | cmux#51591 | cmux#54975; 2026-11-28 Aziz undid #51591, so there is no Loading chat line and the flow checks the starting state | chat-slow-history-loading | StartingAgentSourceTests | yes |
| 17 | macOS half of the kit stops compiling and hides test reds (PR audit) | cmux#56000 | cmux#55509, #56732 | kit-macos-swift-test | `swift test` NoRawTimeoutCopyTests | yes |
| 21 | Open on iPhone installs sign-in data in the previous web view when crossing ordinary/private pages; an obsolete handoff can reopen a page (caught in integration review before merge) | cmux#62304 integration | cmux#62304 | browser-site-data-destination | SiteDataHandOffTests, NativeBrowserTabTests | yes, destination-store and cancellation assertions |
| #74324 | A Mac browser tab on a localhost dev server that wasn't running (Aziz's iPhone, right after a NIGHTLY update, I61): the Mac restored the tab under a new surface id, the phone took it for a new tab and Open New Pages: Automatic opened `127.0.0.1:8791` on the phone, where the Mac refused it; the card's Mirror button was a giant white pill with invisible text (the shell's white tint in a prominent large button) | placement keyed by `s<surface>` only; the card's `.glassProminent` `.large` buttons | cmux#74324 | browser-localhost-server-down | BrowserPagePlacementTests, LocalhostForwarderTests, BrowserLocalhostErrorUITests | no: no test restarted a Mac under a placed tab, and verify's browser demo had no refused localhost page |
| 24 | Feed "N new" pill stops short of the top over tall rows | 1d014c9a, bd60cf21 | cmux#66553 | feed-new-pill-lands-at-top | FeedJumpLandingTests, FeedReadBackPillTests; FeedNewPillTapUITests joins once cmux#69446 lands (stock simulators only until then) | yes |
| 25 | Feed rows shift under the reader as new rows arrive while scrolling (FEED-15, Aziz's iPhone 16 Plus at 517b1e7f) | latent: the table holds rows above at a 140 pt guess and keeps the first row by its index | cmux#70023 | feed-reader-stays | FeedReaderStaysTests, FeedArrivalShiftUITests (14 cases; 5 known reds marked non-strict expected failures until cmux#72334) | yes |
| 28 | Streamed browser page shrinks in width too for a moment when the keyboard shows (the old picture fitted into the shortened page until the Mac answered); the Keyboard button sat 10 pt off the ‹ › dock's line; the key bar was a slab of blue glyphs (Aziz, real iPhone 16 Plus); with the horizontal tabs the ‹ › showed at the page's top left and the bottom address covered the Keyboard button (Aziz, cmux INTERNAL); with the bottom placement the kit's ‹ › dock sat on the left end of the bottom address, covering "127.0.0.1" (I61, Aziz's iPhone 16 Plus, dark) | latent since the streamed page's keyboard layout; the row since the horizontal tabs (#73890) | I30 | browser-keyboard-height-only | StreamVideoFrameTests, StreamedBrowserControlsTests, BrowserBottomRowTests, BrowserKeyboardResizeUITests, BrowserRowNoOverlapUITests | yes |
| #69446 | Feed math rows spawn a WebContent process per prepared cell: 4,481 processes and 58 GB in one simulator during FeedNewPillTapUITests; queries take 2-13 s | Feed web bodies (prepareForReuse the only return) | cmux#69446 | feed-web-bodies-bounded | FeedWebEngineBoundTests, FeedWebEngineCensusUITests | no: verify runs never counted processes; the census test now does |
| #71601 | Workspaces New Workspace toolbar button stays grayed out on iOS 26 after starting disabled during setup or channel drop because `UIKitBarButtonItem` for `Menu(..., primaryAction:)` does not re-enable in place | NewWorkspaceButton `.disabled(target == nil)` on `Menu(..., primaryAction:)` | cmux#71601 | new-workspace-toolbar-enables | NewWorkspaceToolbarButtonTests | yes |
| #71601 (slow link) | Same gray New Workspace on a TURN relay over cellular: each 1.3 MB `list-workspaces` (and the 1.9 MB `list-personal`) was cut at a fixed 15 s and asked again, so the list never went live (on the tip the setup also waited for its `list-personal`; the 11-22 setup does not ask for it) | WorkspaceSync refresh deadlines | cmux#71601 | workspaces-bind-on-slow-link | DaemonClientSlowReplyTests | yes |
| 26 | iPhone terminals stay on their placeholder once the Mac re-registered (new device id, same machine): `AppStore.workspace(id:)` returned the old, offline registration's saved copy of the workspace, so its terminal tabs named a Mac with no session and never sent `attach-surface` | latent; showed after the Mac re-registered on 2026-11-29 | cmux#73309 | terminals-after-mac-reregisters | ReregisteredMacWorkspaceTests | partly: verify runs this kit suite on store fixtures; it never registers a Mac twice or opens a terminal over a real link (no `pair_e2e`) |
| 27 | iPhone Workspaces list on a big Mac: the whole `list-workspaces` (1.3 MB at 295 workspaces) came as one line that outlived the reply deadline over a relay and held every other request on the link behind it (on the tip the list stayed on the first window's pinned rows) | latent; showed once the Mac's tree passed what the link carries in 15 s | cmux#73332 | whole-list-in-pages | WholeListPagesTests | no: verify's Mac is small and on a fast link |
| 28 | Tapping a Mac workspace group's header on the iPhone did nothing (Aziz, 2026-12-03): the Workspaces inbox updated rows changed in place without a whole build, and a fold changes every member's group in place (same id), so the section kept the old group and its header and rows stayed on the old fold; a Mac-side fold, rename or color never showed either | cmux#73724 | cmux#73986 | workspace-group-fold | WorkspaceInboxPatchTests (aGroupFoldShowsInItsSection), GroupCollapseUITests | no: no test changed a group in place, and verify's demo data has no groups (now `CMUX_MOBILE_MOCK_GROUPS=1`) |
| 29 | The iPhone's Workspaces list opened flat (the daemon's order, no groups) and jumped into the Mac's groups about a second later, at every launch and reconnect (Aziz's TestFlight build, 2026-12-03): a bind cleared the Mac's arrangement and drew its first list without it, though the cache and the list before held the groups; the arrangement is read one round trip after the list | latent since the phone read groups from `list-personal` | this PR | workspace-groups-on-first-list | WorkspaceFirstListGroupsTests | no: no test looked at a bind's first list with groups, and verify's demo data has none |
| 30 | Every pull to refresh on the iPhone's lists moved all the rows 60 pt down and back up (Aziz's recording, 2026-12-03: "there's always a weird loading spinner at the top"): `ListPullToRefresh` held a 60 pt slot above the rows while the refresh ran, as UIKit's control does | since `ListPullToRefresh` was written (2026-11-13, verify/pull-to-refresh.md), whose slot copied `UIRefreshControl` | this PR | list-refresh-keeps-rows | WorkspacesPullToRefreshTests, HomePullToRefreshUITests | partly: the kit tests drive the control frame by frame; the UI test pulls Home's list on a simulator |
| 31 | The Workspaces row being read moved a line when a row above it gained or lost its status line (an agent starting or stopping), under a busy Mac (Aziz's recording, DEV 35a4e710, 2026-12-03: "so much vertical shifts"): the list redrew changed rows in place without keeping the reader, as it does for rows arriving or moving | latent since the list redrew changed rows in place (`reconfigureShown`) | this PR | workspaces-reader-under-load | WorkspacesRowsGrowInPlaceTests | no: the flood's rows always have a status line, so none grew or shrank |
| 32 | The iPhone's Workspaces were not the Mac sidebar's order at every moment (Aziz, 2026-12-03: "workspaces and workspace group order that isn't in Needs You should be exactly the same as in Mac"): a Mac seen for the first time drew its first list in the daemon's order, flat, until its arrangement came a round trip later; a group with no workspace, or whose every row needed the person, drew its header after every row instead of at its Mac place | latent since the phone read the sidebar document | this PR | workspaces-mac-order | WorkspacesMacOrderContractTests, WorkspaceMacOrderTests | partly: verify runs these kit suites on sidebar documents and a replayed daemon; it never compares with a real Mac's sidebar (no `pair_e2e`) |
| 33 | The Workspaces row being read moved down a row for every workspace that arrived while the person was on another tab or in a workspace, and stayed there when they came back (improve-loop tour on 44c957c0, iPhone 17 Pro, 500 busy agents: 61.3 pt with no finger down after an open-and-back and a tab round trip) | latent: the list kept the row being read in place only while in a window (`readingAnchor` returned nil out of it), and it keeps applying the Mac's changes while away | this PR | workspaces-reader-under-load | WorkspacesAwayAndBackTests, WorkspacesStressUITests (testAwayAndBack) | no: every reader test ran with the list on screen |
| 34 | A glass circle drew behind the iPhone's pull to refresh wheel for the first 0.25 s of a refresh, then dropped out in one frame (Aziz's recording, build 72af8318, 2026-12-03: "a weird glass circle background somewhere behind the spinner"): `ListRefreshIndicator` faded a 40 pt `UIGlassEffect` in under the turning wheel, and a refresh that ended under a held finger started another at once, so the glass came back | #74180 (glass under the turning wheel) | this PR | list-refresh-wheel-only | WorkspacesPullToRefreshTests, WorkspacesPullToRefreshUITests | partly: the kit tests check every state of the control for a view, blur, fill or shadow behind the wheel; the UI test films the Workspaces pull (cancelled and full, light and dark) for the frames |
| #74483 | With the keyboard up over Claude Code, a transcript row showed half hidden under the pinned header, its text cut by the header's hairline (Aziz's phone, 2026-12-04): the header band was exactly three rows from the area's top while the body under it is bottom-pinned, so the band ended inside a body row | since the top exception pinned the header (2026-11-15) | this PR | terminal-tui-header-rows | TerminalGridSizingTests (theHeaderBandEndsOnABodyRowBoundary), TerminalKeyboardNoResizeTests, TerminalKeyboardNoResizeUITests (testAStreamingAgentKeepsWholeRowsUnderItsHeader) | no: the header test checked whole rows from the area's top, not the body's row boundary |
| #73210 | Workspace groups drawn at the end of the iPhone's Workspaces list while the Mac's sidebar draws them in place: the phone placed groups by `list-personal`'s approximate `top_index`, not the sidebar document | latent since the phone read the document's order | cmux#73210 | workspace-groups-follow-document | SidebarArrangementTests (groupedWorkspacesFollowTheDocumentsOrder) | no: no test arranged groups with the document, and verify's demo data has none |
| #73659 | Every iPhone Screen Sharing session (a Mac's screen and the demo desktop) fails the RFB handshake with "no VNC rules channel": the shared CmuxVNC asks its handshake rules of Rust over an injected channel, and the 11-22 reset removed the phone's side (the link FFI's `vnc_json`, `ScreenSharingVNCRules`) | cmux#73277 (reset of cmux-next-ios/ to 11-22 over the shared CmuxVNC of cmux#59890) | cmux#73659 | screen-share-vnc-rules | ScreenSharingVNCRulesTests, ScreenSharingViewerTests (theStreamsScreenCarriesTheVNCRules) | no: no test checked that a session the phone makes has the rules; the flow's paths now cover the phone's sources, vnc.rs and the shared handshake |
| #73221 | The onboarding intro's screenshot strip jumped up 54 pt and grew on the last page, when Skip left the navigation bar and the empty bar collapsed (Aziz, 2026-12-02) | cmux#45856 | cmux#73221 | onboarding-intro-strip | testFlowIntroStripPages (OnboardingFirstRunUITests), IntroTourTests | yes, the strip's frame check |
| #73881 | "The shell ended." flashed while a workspace focused on a terminal opened (Aziz, I20, 2026-12-03): the Mac lists a lazily parked shell `dead` with `relaunch.on_show` until the phone's attach starts it, and the phone read `dead` alone as ended | the Mac's lazy start (2026-11-19) against the phone's `DaemonTree` reading | cmux#73881 | terminal-open-no-false-shell-ended | ShellEndedWhileOpeningTests, NoEndedOverlayGuardTests, ShellEndedOverlayUITests | yes, the overlay sampled through warm, cold and slow opens; the card is gone (Aziz: "I should never see this"), a source guard fails on its words |
| #73898 | Chief chat on TestFlight (Aziz, 2026-12-02): a photo drew as a tall empty gray balloon (the Cloud backend never downloaded a photo's bytes), and a right swipe on a "Still can't answer" note threaded under a message not loaded committed and opened nothing | latent: ChiefCloudBackend decoded without photo bytes; enterReplyMode rooted the thread at a parent not loaded | cmux#73898 | chief-message-shapes | ChiefCloudPhotoTests, ChiefMessageShapesUITests | no: no test had a Cloud photo, or a reply whose parent was not loaded |
| #74169 | iPhone terminals opened from New Tab stayed on "Connecting to <Mac>…" and Retry did nothing (Aziz, 2026-12-03, "why can't I connect to a terminal from my build rn"): the list prepared the Mac's tab's card on a live session before the local tab took the Mac's id, so the takeover kept the local placeholder under an id marked live and never attached; a takeover before the Mac's tree listed the tab was never offered its session either; and Retry was a no-op while an attach waited on a silent link | cmux#73890 (instant new tab) | cmux#74169 | terminal-new-tab-attaches | TerminalNewTabTakeoverTests, DaemonTerminalRetryTests, TerminalAttachUITests | yes: both kit suites and the UI suite fail on the broken build |
| #73910 | A new chat opened from the paged strip looked hung when its Mac refused it (Aziz, 2026-12-03): the chat took the keyboard, the refusal card sat under the composer and keyboard, and a prompt sent meanwhile waited in the queue for good; a slow answer to the folder question was taken for an older Mac | cmux#73890 | cmux#73910 | new-tab-refused-no-hang | PendingTabAgentSourceTests, NoFolderAgentStartTests (aFolderQuestionTheMacLeftUnansweredIsAskedAgain), NewChatRefusedUITests | no: no test sent a prompt to a new chat the Mac then refused |
| #73992 | The quick slide dock's landing put the tab's card in the wrong place and at the wrong scale (Aziz, 2026-12-03: "the tab rect ends up in the wrong place and wrong scale"): the landing grew a rect computed from the tile's centre and a 0.86 scale effect on top, from a card whose still was swapped for the live card at the lift; and real terminal tabs' dock cards were empty rects (the frozen preview cut the frame to the grid card's bottom rows, and the flat check sampled a 64x128 grid) | cmux#73891 | cmux#73992 | quick-slide-dock-landing | QuickSlideLandingUITests (a per-frame trace of every landing: start, end, overshoot, monotonic edges, jump ratio), QuickSlideLandingTests, TerminalCardCropTests | no: no test read where the card was frame by frame; the landing trace now does |
| #73726 | A cold launch straight into a workspace (a restored session, a `cmux://workspace/…` link) left the shell offline: no Agent Chats, and the terminal said "Still connecting to <Mac>" over a link that was up. RootView built the shell again once its coordinator arrived, the kept model stayed on the offline backend, and the new view's change-only `onChange(of: live)` never fired (pair 1 over a real link, 2026-12-03) | latent since the shell's model was kept (KeptModel) | cmux#73726 | shell-attaches-live-on-cold-launch | ShellAttachesLiveOnColdLaunchTests | no: no test built the shell again after its coordinator arrived; fleet rigs that launch straight into a workspace hit it |
| #74236 | A new agent tab on the iPhone (Aziz's TestFlight, 2026-12-03, I51): "Agent hasn't started in this tab. Send the first message from cmux on <Mac>…" above the composer the moment it opened, under a circled terminal glyph; the phone could not start the chat itself | latent: `UnboundAgentSource` said so on open and on every Send; the empty state drew `AgentBrandMark` (terminal for an unknown agent) | cmux#74236 | agent-tab-starts-from-first-message | UnstartedAgentTabTests, ChatEmptyStateFitTests, AgentChatStartOnSendUITests | no: no test opened a tab the Mac lists without a session, and the demo chats all have one |
| #74505 | cmux INTERNAL on the iPhone opened to a black screen and was killed by the watchdog (0x8BADF00D, 98% CPU), even after a reinstall (2026-12-04): with horizontal tabs' live neighbours, two agent chats of one pane each wrote their own resting stack to `UserDefaults` from `updateUIViewController`; each write posted `didChangeNotification`, `@AppStorage` re-ran the tabs screen, which measured both chats again, forever | cmux#73890 (two chats mounted at once) over the per-update defaults write | cmux#74505 | agent-chats-live-neighbours-no-defaults-loop | RestingStackMemoryTests | no: no test mounted two chats of one pane, and no test counted defaults writes per update |
| #74653 | Send in an agent tab nobody had sent in said "Update cmux on Aziz's MacBook Pro (NIGHTLY) to start this chat. Not sent." on a Mac whose daemon starts such chats (Aziz's iPhone 16 Plus, ios-next 3926ca24, 2026-12-04: "why does agent gui still not work on my phone?"): the phone read `agent-session-start-app-tab-v1` from the Mac host's `version` list, which names only the host's own services, so every current Mac read as older; and a tab with no agent picked would have started a harness called "agent" | cmux#74236 (the start-on-send gate read `macCapabilities`) | cmux#74653 | agent-start-reads-the-daemon | pair-e2e `start-on-send` leg (trailer `Pair-E2E-Start-On-Send: 1`: a first message from the phone in a Mac's unbound agent tab, the agent's reply, video); StartOnSendAgentSourceTests | no: the kit tests set the capability straight into the host list the phone read, and no paired run sent a first message from the phone |
| #74130 | Aziz, 2026-12-03: a tap on a web page's tab in the top toolbar opened the address field; it should open the tab's menu, for every tab kind. Then on his phone (DEV 40f58042): "Tapping a tab in the horizontal paged scroll doesn't give me a context menu", and no chip tap did anything | cmux#73872 (the top toolbar, whose active chip edited a web page's address); cmux#73891 (the quick slide's hold, live from touch-down, won over every chip's tap) | cmux#74130 | tab-chip-menu | ChipTabMenuUITests (taps on the neighbour chip, then on the current one; quick slide on and off) | yes, the trace of each tap, the native menu and no address field |
| #74130 | Aziz, 2026-12-04, on his phone: the tab grid's (+) had moved from the bottom-left into the top row beside Done, and its "N Tabs" label was gone ("the position of the + shouldn't have been changed; it should remain in the bottom left") | cmux#73872 (the top toolbar placement moved the grid's controls into its top row) | cmux#74130 | grid-bottom-bar | GridBottomBarUITests (1, 2 and 50 tabs; light, dark; both placements) | yes, the bar's positions and its count's text |
| #74024 | A grey band under the iPhone's top toolbar over the black agent chat: the paged strip drew its own band of each page's color, and the chat's came from the Mac theme's chat look, which the chat does not draw (Aziz, 2026-12-03) | cmux#73890 | cmux#74024 | top-scroll-edge | TopScrollEdgeUITests (the dark chat's edge is black), TopColorTests | no: no test read the pixels above the chat |
