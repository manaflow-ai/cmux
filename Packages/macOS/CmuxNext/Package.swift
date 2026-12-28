// swift-tools-version: 6.2

import Foundation
import PackageDescription

// Umbrella package for the cmux-next app (plans/cmux-next/shell.md).
// The Xcode target `cmux-next` compiles only App/main.swift and links the
// `CmuxNextApp` product; every other line of app code lives here, split into
// modules so later agents can work on them in parallel.
//
// Dependency direction (no cycles, no upward imports):
//   CmuxNextApp -> every feature module
//   CmuxNextBridge -> Daemon, Layout, Sidebar, Tabs (App-layer mapping, testable)
//   CmuxNextBrowserCore -> Compat, Wakeups (the browser's engine-neutral values and protocols; Browser re-exports it)
//   CmuxNextFavicons -> CmuxNextBrowser, CmuxNextCompat, CmuxNextTabs (public read-only favicon leaf)
//   CmuxNextTabs, Sidebar, Layout, Browser -> CmuxNextDesign; Tabs, Home -> DesignTokens (the tab close rule); Tabs, Sidebar -> CmuxNextIcons; Palette -> Design, Actions; Tabs -> CCmuxAppFFI (the gooey tabs' goo plans, cmux-motion)
//   Feature UI modules never import CmuxNextDaemon; the App maps daemon state into their view models.
//   CmuxNextTerminal -> CmuxNextTerminalGeometry, CmuxNextCopyMode (pure), CmuxGhosttyKit (binary), CCmuxAppFFI (predictive echo)
//   CmuxNextTerminalSharing -> Actions, Compat, Daemon, Devices, Settings, Terminal (the daemon's size state as the
//     terminal's chip and Connected Devices, and the terminal.connectedDevices action's binding; the App wires it)
//   CmuxNextCompat -> swift-atomics, system frameworks (back-ports of newer system APIs for the
//     macOS 14 floor: Mutex, Atomic; any module may import it; plans/cmux-next/macos-floor.md)
//   CmuxNextWakeups -> Compat, Signposts, CCmuxAppFFI (Interactivity: the interactivity policy), system frameworks (the only sanctioned wakeup primitives:
//     FrameScheduler, DemandTimer, Backoff, WakeupLedger, and the one main-thread scheduler's
//     per-frame budget MainFrameBudget; plans/cmux-next/idle-wakeups.md, main-thread-budget.md)
//   CmuxNextDesign -> CmuxTheme, CCmuxAppFFI (cmux-motion curves and color mix), Icons (OverflowButton's glyph), Signposts (the resize steps' records); CmuxNextActions -> Signposts, CCmuxAppFFI (the action catalog); CmuxNextDaemon -> Wakeups
//   CmuxNextSignposts -> Compat, system frameworks (always-on os_signpost intervals, the one name catalog, CommitBoundary,
//     the opt-in MetricKit mirror for hang reports)
//   CmuxNextDesignTokens -> Compat, CmuxTheme, CCmuxAppFFI (Design's values without views: tunables,
//     motion tokens, theme specs, settings enums; CmuxNextDesign re-exports it)
//   CmuxNextIcons -> system frameworks only (the cmux icon pack, catalog, renderer and Icon view)
//   CmuxNextAgentPane -> CmuxNextAgentPanePlacement (pure right-column placement, no dependency; re-exported)
//   CmuxNextChiefMemory -> Design (the built-in Memory Inspector: model and view; the App supplies its daemon-backed source)
//   CmuxNextSettings -> Design, Actions, CCmuxAppFFI (cmux.json load/watch/apply, SettingsSchema; the reads in Rust)
//   CmuxNextSettingsWindow -> Settings, Design, Icons, Actions, Wakeups, Compat (Debug Settings, SwiftUI; Settings deep links and the string catalog the React Settings page reads)
//   CmuxNextControl -> Actions, Settings, Signposts, Daemon, CCmuxAppFFI (perf.record reads SignpostTally, debug.perf the flight recorder; app control socket; no UI; Compat/ forwards cmux CLI verbs to cmux-tui;
//     Diagnostics/AppHealth asks the Rust health model, cmux-health-core)
//   CmuxNextCloud -> CMUXAuthCore, CmuxAuthRuntime, CCmuxAppFFI (Stack auth, the daemon's Cloud API calls, the Cloud start's Rust decisions,
//     WireGuard hub and cmux-tui remote links; no UI, no daemon)
//   CmuxNextRemote -> CmuxNextCloud (SSH machines: ssh argv, probe, install, relay policy; no UI, no daemon)
//   CmuxNextMobile -> CCmuxAppFFI (phone host model, pairing and the mobile.* compat adapter; no UI; the rules in Rust)
//   CmuxNextUpdater -> Design, Icons, CmuxUpdater, Sparkle, CCmuxAppFFI (the pre-warm record, the install gate) (update checks, appcast probe, update sheet; no daemon)
//   CmuxNextMallocZone -> libSystem only (C: the delegating default malloc zone that lets the
//     Chromium framework load later from another thread; plans/cmux-next/browser-isolation.md)
//   CmuxNextRemoteLayer -> QuartzCore only (ObjC header: CALayerHost, the remote layer a layer-hosted
//     Chromium page draws through; plans/cmux-next/cef-layer-hosting-DESIGN.md)
//   CmuxNextRemoteLayerPane -> Compat, Control, Design, Devices, RemoteLayer, Settings, Wakeups, CmuxRemoteLayerKit,
//     CmuxRemoteLayerWire, CmuxTheme (any-content panes: a helper process's context in a pane, its input, crash and hang
//     states, the helpers the person added and the control methods; the App opens its tabs; the Kit: this cmux as
//     another cmux's helper, RemoteLayerEmbeddedApp)
//   CmuxNextBrowserImport -> CCmuxAppFFI (imported cookies' sync), system frameworks (browser detection, parsers, importer; no UI)
//   CmuxNextBrowserHistory -> Browser, Daemon, Compat (a browser tab's saved history across relaunches; no UI)
//   CmuxNextOnboarding -> Design, Icons, BrowserImport (first-run window; the App supplies OnboardingServices)
//   CmuxNextHomeModel -> DesignTokens, Icons, CmuxHomeCore, CmuxHomeRender, CCmuxAppFFI (the Home models, tunables
//     and their strings that code outside the Home views reads: Chief roster, avatars and engines, contacts, group and
//     invite outcomes, pins, dock mode, chat colours; HomeRules, the Rust home rules' caller over cmux_home_call,
//     which ChiefViews and HomeEngine also call for the welcome.* and mapping.* ops; no views, no MessagesLab, no daemon)
//   CmuxNextHome -> Compat, Design, Dictation, HomeModel, Wakeups, MessagesLabHome (the Home transcript: MessagesLabAppKitNative's
//     vendored code over the shared HomeStore; no daemon; plans/cmux-next/home-mac.md),
//     MessagesLabSidebar (MessagesLab's conversation list, the v1 sidebar seam)
//   CmuxNextHomeEngine -> AgentPane, Actions, Cloud, Compat, Daemon, Design, Home, HomeModel, Icons, Wakeups,
//     CmuxHomeCore, CmuxHomeRender, CmuxAgentQuestion (Home sources, Chief host and migration, Home strings; the cloud
//     lease and masking rules from cmux-home-rules over HomeModel's HomeRules; the App supplies HomeService over AppServices)
//   CmuxNextDaemonService -> Daemon, Actions, AgentPane, Apps, Compat, Control, Layout, Wakeups, WindowRules (Update When Idle)
//     (DaemonService: one machine's daemon connection, command funnels, launch snapshot; FrameBatcher;
//     the Refusals and Cloud strings it shows; no AppServices; the App sets its launch-mark hook)
//   CmuxNextFocusUI -> Actions, Design (AppKit overlays of keys: the shortcut hint overlay and capture
//     waiter, the which-key controller, overlay, rows and strings; the focus state machine, key rules
//     and key delivery stay in the App)
//   CmuxNextComputerUse -> Compat, Wakeups (the embedded cmux Remote, the live sessions model and the
//     Screen Sharing helper's signed launch; Computer Use itself runs in cmux Remote's worker; setup stays in the App)
//   CmuxNextHistory -> Design, Icons (history model and addresses; the History page is React; no daemon)
//   CmuxNextHistoryDaemon -> Daemon, History, Wakeups (the daemon history module's client, `history-v1`)
//   CmuxNextStash -> Compat, Daemon, DaemonService (Stash on this Mac's daemon: Save and Close, the
//     Stashed Tabs page's restore and delete; the App answers StashHost)
//   CmuxNextFeedback -> Actions, Compat, Design, Icons, CmuxEgress (Help > Send Feedback: Classic's composer and its client
//     for cmux.com's feedback route; the App presents it)
//   CmuxNextAppInstallLink -> Compat, Daemon (cmux.com's Open in cmux link: forwards it to the bundled
//     `cmux apps install-link`, shows its consent card and runs Install only on the person's yes)
//   CmuxNextBrowserAutomation -> Browser, Compat, Wakeups, CCmuxAppFFI (the WebKit driver; its rules in Rust, cmux-browser-rules)
//   CmuxNextHistoryPages -> BrowserAutomation, Design, Pages, Settings, Stash, Wakeups (the React
//     History and Stashed Tabs pages' native ops: Cookie Backups, stash restore and delete with Undo)
//   CmuxNextAppHealth -> Compat, Control, Daemon, Design, Pages, Server, Settings, Wakeups (app health's
//     feeds and repairs around Control's AppHealth, its popover card and footer line; the App makes and starts it)
//   CmuxNextPages -> Design, Settings (the one host for React pages: PageWebView, cmux-page://<id>/
//     scheme, engine-neutral bridge, PageRouter + PageProvider; no daemon; the App supplies providers;
//     plans/cmux-next/react-pages.md)
//   CmuxNextCodeRouter -> Compat, CmuxEgress (provider sign-in detection, the CodeRouter control-plane
//     client, pasted-key Keychain store, account row state; no UI, no daemon; plans/cmux-next/coderouter.md)
//   CmuxNextAccounts -> Actions, AgentPane, AgentUpdates, Cloud, CodeRouter, DaemonService, Design, Icons, Onboarding, Pages,
//     Settings, Wakeups (Settings > Accounts, the GitHub App connection and the onboarding step; the App supplies
//     AccountsServices; Settings > Agents > Harnesses, the provider accounts routing may use, and the first-run
//     Agents step's sign-in source)
//   CmuxNextAgentIntegrations -> Daemon, Pages, Settings (Settings > Agents > Agent integrations: relays the bundled
//     CLI's `agent hook status|install|uninstall`; the App supplies the CLI's location)
//   CmuxNextBookmarks -> Design, Icons, WindowRules (bookmark tree per browser profile, Netscape HTML, ranking, file store,
//     cmux://bookmarks page, bookmarks bar, edit bubble; no daemon; the App supplies the store)
//   CmuxNextResources -> Compat, Wakeups (hover-card CPU/memory: aggregation, on-demand sampler, lines;
//     no daemon; the App supplies the samples). Tabs and Sidebar show it.
//   CmuxNextTaskManagerPage -> Pages, Resources, Settings (the React Task Manager page's model lifetime, kill
//     rule and snapshot stream; the App opens the tabs and runs the kill action)
//   CmuxNextAgentPane -> Design, Actions, Dictation, CCmuxAppFFI (WKWebView host for the React agent pane and the acpmux
//     handshake; the page talks to acpmux itself; no daemon; the page frames' duplicate-key check in Rust)
//   CmuxNextAgentCursor -> CmuxAgentCursor (vendored), CmuxAgentCursorKit (the shared cursor); input events to commands
//   CmuxNextAgentCursorVisibility -> CCmuxAppFFI (visibility of a cursor target: snapshot in,
//     visible / hidden anchor / not drawn out, from cmux-focus-core's rules through the typed app FFI call;
//     no AppKit; the App builds the snapshot from the live models)
//   CmuxNextWorkspaceNaming -> Bridge, BrowserCore, Compat, Daemon, DesignTokens (hq#1957: the name a workspace takes from a moved
//     tab or its front tab, and the one-time rename; pure rules; the App supplies its pages and the rename command)
//   CmuxNextAgentActivity -> Design (Agent activity pane: computer use sessions, timeline, prototype layouts;
//     a projection of the CUA host; no daemon; the App supplies the source; plans/cmux-next/computer-use.md)
//   CmuxNextAgentUpdates -> Actions, Compat, Daemon, Pages, Settings (Settings and palette agent CLI
//     updates as owner-bound terminal jobs: intents, receipts, outcomes; the App supplies the route glue)
//   CmuxNextFileGrid -> system frameworks only (the thumbnail grid: tiles, thumbnail cache, drag
//     out, drop reading, Quick Look and the command menu; it reads and changes no files)
//   CmuxNextScreenshots -> CCmuxAppFFI, Compat, Design, FileGrid, Files, Settings, Wakeups (the Screenshots pane,
//     screenshot sources and file operations, and window capture with page and overlay compositing; the rules are
//     cmux-screenshots' through the app FFI; the App supplies the workspace and Chromium page images)
//   CmuxNextAgentLanes -> AgentActivity, Apps, Bridge, Sidebar, Wakeups (the acpmux `_acpmux/watch` feed for turn
//     states and lanes, cx-v9k2f, the sidebar's Priority view and its Chief item with its App Store card)
//   CmuxNextApps -> Actions, Design, Icons, Wakeups, HomeCore, HomeRender (app platform: manifest model, scene store + native renderer, JavaScriptCore
//     prototype engine, prototype registry, App Store window, chat widget host; no daemon; the App supplies the
//     operation sink; plans/cmux-next/app-platform.md)
//   CmuxNextFocus -> CCmuxAppFFI (the window focus machine: focus state view, events, effects,
//     topology, and FocusMachine in the input router's cmux_input_* C ABI (FocusInput); no AppKit; cx-8w027.2)
//   CmuxNextWindowRules -> CCmuxAppFFI, Daemon (the window handlers' rules, asked of cmux-window-rules over the
//     app FFI's JSON channel, ops window_*: facts in, decisions out; no AppKit)
//   CmuxNextChecklist (no deps): the workspace checklist's strings (the Todo page and its refusals)
//   CmuxNextServer -> Design, Icons, Pages (server menubar panel, pairing, approver sheet and health prototypes,
//     the Machines section page
//     over a projection of `server.status`; no daemon; the App supplies the source;
//     plans/cmux-next/server.md)
//   CmuxNextRemoteView -> Design, Icons (remote desktop pane: decode, presenters, chrome, input capture;
//     no daemon; the App supplies the stream source and input sink; plans/cmux-next/remote-desktop.md)
//   CmuxNextMacScreen -> Compat, Settings, Wakeups, Actions, Control, Design, RemoteView, Devices, Phone, CmuxScreenKit (Mac Screen tabs:
//     another Mac's screen as a WebRTC stream, the user's devices from the device hub, pairing home page (DEV), Share This Mac host,
//     host approval prompt, Settings > Devices state, this Mac's displays as the iPhone's surfaces; CmuxScreenKit links WebRTC.framework)
//   CmuxNextDevices -> Compat, Wakeups, CCmuxAppFFI (the device hub: Secure Enclave device identity, the signed
//     HTTP client, the User DO socket, relay sealing and the @Observable DeviceHub; no UI; the App
//     supplies the account token and the hub URL; docs/device-hub/PROTOCOL.md)
//   CmuxVNC (Shared) -> system frameworks and libz only (RFB client; CmuxNextRemoteViewSessions adapts it to the pane
//     as a RemoteViewFrameSource for `via=vnc` records; remote-desktop.md 12)
//   CmuxNextRemoteViewSessions -> Compat, Design, Icons, Settings, Browser, RemoteView, RemoteBrowser, CmuxVNC,
//     CmuxVNCDemoServer (the remote_view browser tab and, in DEV builds, its live part: the mock desktop, the rd debug host, and `via=vnc`
//     with its source, input sink, saved sign-ins and sign-in sheet; the App makes one per tab)
//   CmuxNextServerHelper -> system frameworks only (privileged helper XPC protocol, fix allowlist,
//     same-team listener; plans/cmux-next/server.md 9.4); the App links it for the client side
//   CmuxNextServerHelperDaemon -> ServerHelper (the root helper executable; bundled by
//     scripts/cmux-next/bundle-server-helper.sh, not linked into the App)
//   CmuxNextDictation -> Wakeups (on-device speech: SpeechAnalyzer, SFSpeechRecognizer fallback,
//     the session state machine; no UI)
//   CmuxNextErrorJournal -> system frameworks only (the bounded, deduplicated error journal
//     `cmux errors` reads: app log, page consoles, acpmux and Chief logs, crash reports)
//   CmuxNextFiles -> system frameworks only (Files pane core: listing, FSEvents, file operations,
//     Undo, the pane model; no AppKit; plans/finder-parity/PARITY.md)
//   CmuxNextFilesUI -> Files, Design, Compat (the Files pane's AppKit views: list, icons, columns,
//     path bar, Quick Look, drag in and out)
//   CmuxNextCrashReporting -> Compat, Wakeups, CmuxSentryReporting, Sentry (crash and exception reports
//     to Sentry: consent, channel environment, release, scrubbing; the run marker's background file
//     writer, RunMarkerFile; no UI, no daemon; cx-urd.58)
//   CmuxNextTestSupport -> system frameworks only (helpers test targets share, under Tests/; no
//     product links it)
//   CmuxNextSessionTransfer -> Design, Settings (Move Sessions from Another cmux Build: the
//     transferable session and peer values, the picker and the toast text; no AppKit, no daemon;
//     the App's SessionTransferService discovers peers and moves sessions; cx-yxmkh)
//   CmuxNextHangReports -> Compat, system frameworks, MetricKit (opt-in hang reports for NIGHTLY:
//     MetricKit and watchdog inputs, allow-list redaction, leak scan, rotating install id, outbox,
//     upload; no UI, no daemon; plans/cmux-next/hang-reports-DESIGN.md)

/// Settings shared by every UI target: Swift 6 mode, main-actor by default.
let uiSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

/// The daemon client is not main-actor by default: one actor owns the socket.
let daemonSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

/// The app's ONE Rust static library, CCmuxAppFFI (cmux-tui/crates/cmux-app-ffi):
/// the remote desktop core C ABI (module CCmuxRdFFI), the sidebar layout
/// reducer C ABI (module CCmuxLayoutReducerFFI), the palette ranker C ABI
/// (module CCmuxPaletteRankerFFI) and the action catalog C ABI (module
/// CCmuxActionCatalogFFI) over one Rust runtime. Every
/// build links it from one pinned release
/// (.github/workflows/app-ffi-release.yml). Apple's compact unwind
/// holds at most three personality routines per image (C++, iroh, this one),
/// so a new in-tree C ABI joins cmux-app-ffi, never another static library
/// (scripts/cmux-next/check-app-personalities.sh fails the app build above
/// three). The pin lives in app-ffi-pin.json next to this file: the release
/// url (its tag names the source sha) and checksum, read below by one
/// fixed loader block (scripts/ci/app_ffi_pin.py loader(), which every gate
/// checks). Its first line repeats the checksum: SwiftPM caches an evaluated
/// manifest by this file's text, so a re-pin rewrites that file and this one
/// line together (scripts/cmux-next/repin-app-ffi.sh), never anything else.
/// scripts/cmux-next/check-app-ffi-pin.sh fails CI when the FFI sources
/// differ from the pinned source sha.
// app-ffi-pin-checksum: a2843616463ea1aa0e7e3c49c5db08e32658e3482fb143f7979905f3326081d4
struct AppFFIPin: Decodable {
    let url: String
    let checksum: String
}

let appFFIPin: AppFFIPin = {
    let file = Foundation.URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("app-ffi-pin.json")
    do {
        return try Foundation.JSONDecoder().decode(AppFFIPin.self, from: Foundation.Data(contentsOf: file))
    } catch {
        fatalError("Packages/macOS/CmuxNext/app-ffi-pin.json: cannot read the CCmuxAppFFI pin (\(file.path)): \(error)")
    }
}()

let appFFI: Target = .binaryTarget(
    name: "CCmuxAppFFI",
    url: appFFIPin.url,
    checksum: appFFIPin.checksum
)

// The Linux shape: the Linux package jobs (scripts/ci/swift-linux-packages.txt) set
// CMUX_SWIFTPM_TARGET_LINUX and get only the targets below, which build without Apple
// frameworks or binaries (no CCmuxAppFFI, GhosttyKit, Sparkle, Sentry or WebRTC); ChromiumRuntime
// hashes with its PortableSHA256 where CryptoKit is missing. Only those Linux jobs set the variable; every
// other build keeps every target. A runtime read, not a compile-time branch: scripts/ci/app_ffi_pin.py
// refuses conditional compilation in this manifest.
let targetsLinux = ProcessInfo.processInfo.environment["CMUX_SWIFTPM_TARGET_LINUX"] == "1"

// A target that imports CCmuxAppFFI's modules depends on this: the xcframework in the Apple shape, the system
// library (linuxAppFFI, below) in the Linux shape. A plain ternary of string literals, so arch_counts.py reads both.
let appFFIDependency: [Target.Dependency] = targetsLinux ? ["CCmuxAppFFILinux"] : ["CCmuxAppFFI"]

// Debug-only product consumed by Prototypes/UiLayerHost. Keeping this leaf
// separate from CmuxNextApp lets the host build real SwiftUI chrome without
// pulling in the app composition root.
let uiLayerPreviewProducts: [Product] = [
    .library(name: "CmuxNextUiLayerPreview", targets: ["CmuxNextUiLayerPreview"]),
    // The UI shell (Prototypes/UiLayerHost --shoot) draws these modules' playground windows
    // without the app: leaf UI modules only, no Daemon, Bridge, Browser, Terminal or App.
    .library(name: "CmuxNextUiShellModules", targets: [
        "CmuxNextDesign",
        "CmuxNextDesignTokens",
        "CmuxNextSidebar",
        "CmuxNextTabs",
    ]),
    // The UI shell's HomeEngine host (Prototypes/UiLayerHost cmux-ui-home --shoot) draws HomeEngine's playgrounds
    // from an incremental build of HomeEngine and what it needs, without the app composition root.
    .library(name: "CmuxNextUiHomeModules", targets: ["CmuxNextHomeEngine"]),
    // The UI shell's view-module hosts (cmux-ui-layout, -browser, -agentpane, -screen --shoot): one product per
    // module, so a push to one rebuilds only that module, what it needs and its small host.
    .library(name: "CmuxNextUiLayoutModules", targets: ["CmuxNextLayout"]),
    .library(name: "CmuxNextUiBrowserModules", targets: ["CmuxNextBrowser"]),
    // The panes' scenes: the agent pane's and any-content panes' (CmuxNextRemoteLayerPane: its states and approval card).
    .library(name: "CmuxNextUiAgentPaneModules", targets: ["CmuxNextAgentPane", "CmuxNextRemoteLayerPane"]),
    .library(name: "CmuxNextUiScreenModules", targets: ["CmuxNextMacScreen"]),
    // The UI shell's Settings window and Cloud UI hosts (cmux-ui-settings, cmux-ui-cloud --shoot): one product per
    // module, so a push to one rebuilds only that module, what it needs and its small host.
    .library(name: "CmuxNextUiSettingsModules", targets: ["CmuxNextSettingsWindow"]),
    .library(name: "CmuxNextUiCloudModules", targets: ["CmuxNextCloudUI"]),
    // The action catalog's menus host (cmux-ui-actions --shoot): the menu bar, context and main menus it builds.
    .library(name: "CmuxNextUiActionsModules", targets: ["CmuxNextActions"]),
    // The Accounts section host (cmux-ui-accounts --shoot): AccountsSectionView over MockAccountsServices.
    .library(name: "CmuxNextUiAccountsModules", targets: ["CmuxNextAccounts"]),
]

// Debug-only: the preview leaf and its tests share this one condition.
let uiLayerPreviewDefine: [SwiftSetting] = [
    .define("CMUX_UI_LAYER_PREVIEW", .when(configuration: .debug)),
]

let uiLayerPreviewTargets: [Target] = [
    .target(
        name: "CmuxNextUiLayerPreview",
        // Settings and CmuxTheme read the installed app's look (UiLayerAppLook).
        dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
            "CmuxNextCompat",
            "CmuxNextDesign",
            "CmuxNextIcons",
            "CmuxNextSettings",
            .product(name: "CmuxTheme", package: "CmuxTheme"),
        ],
        swiftSettings: uiSwiftSettings + uiLayerPreviewDefine
    ),
    // The library compiles to nothing outside Debug, so its tests carry the
    // same define and compile to nothing there too.
    .testTarget(
        name: "CmuxNextUiLayerPreviewTests",
        dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
            "CmuxNextUiLayerPreview",
            .product(name: "CmuxTheme", package: "CmuxTheme"),
        ],
        swiftSettings: uiSwiftSettings + uiLayerPreviewDefine
    ),
]

// The app's code ships as Contents/Frameworks/CmuxNextApp.framework behind a small
// Contents/MacOS/cmux (App/main.swift), CMUX-629. Chromium's code-sign clone
// (MacAppCodeSignClone, CEFSwitches.swift) hard-links the main executable on every
// launch, which changes its link count and ctime, so XProtect scans that file again
// before the next launch can start: about 500 ms for a 100 MB executable, 20 ms
// for a stub (a pool M4 Pro, Dock launches). A framework nobody links stays scanned.
// The live code build (docs/cmux-next/live-code.md) interposes symbols of the one
// image it links, so it keeps the static link; its xcodebuild settings skip the app's
// Embed Frameworks copy of CmuxNextApp, which a static link does not make
// (scripts/live-code/lib/xcodebuild-args.sh).
let appLinksStatically = Context.environment["CMUX_LIVE_CODE_BUILD"] == "1"

/// The framework's code in the order a launch first runs it (scripts/measure/link-order.sh writes the
/// file from a probe build's launch, scripts/cmux-next/link-order.py): the Release link places those
/// functions first and together, so a cold launch faults in fewer of the framework's text pages. A
/// symbol the file names that the build no longer has is skipped; with no file the link is as before.
/// A live code build or a probe build (CMUX_LINK_ORDER_PROBE=1, which writes the file) reads none.
let appOrderFile = Context.packageDirectory + "/LinkOrder/CmuxNextApp.order"
let appOrderFileFlags: [LinkerSetting] =
    appLinksStatically || Context.environment["CMUX_LINK_ORDER_PROBE"] == "1"
        || !FileManager.default.fileExists(atPath: appOrderFile)
    ? []
    : [.unsafeFlags(["-Xlinker", "-order_file", "-Xlinker", appOrderFile], .when(configuration: .release))]

/// A probe build's framework exports the coverage guards: the app's stub, instrumented too, links them
/// as dynamic lookups (scripts/reload.sh) and binds them here.
let appProbeExportFlags: [LinkerSetting] = Context.environment["CMUX_LINK_ORDER_PROBE"] == "1"
    ? [.unsafeFlags(["-Xlinker", "-exported_symbol", "-Xlinker", "___sanitizer_cov_trace_pc_guard*"],
                   .when(configuration: .release))]
    : []

/// The framework's link, outside live code builds: it exports only the C
/// symbols named `cmux_next_*`, the stub's entry point (`cmux_next_app_main`,
/// CmuxNextApp.swift) and, in a release `swift build --build-tests`, the test
/// support's `cmux_next_test_window_owner` that the window census looks up with
/// dlsym. The static executable linked with `-no_exported_symbols` exported
/// nothing; dead code stripping keeps only what those reach and dyld binds one
/// symbol. The frameworks and flags the app target's OTHER_LDFLAGS gave the
/// static link come along. Xcode passes these flags to the stub's link too, so
/// its Release config no longer sets LD_EXPORT_SYMBOLS = NO (ld refuses
/// -exported_symbol beside -no_exported_symbols); no stub symbol matches.
let appFrameworkLinkerSettings: [LinkerSetting] = [
    .linkedLibrary("c++"),
    .linkedFramework("Metal"),
    .linkedFramework("QuartzCore"),
    .linkedFramework("IOSurface"),
    .linkedFramework("UniformTypeIdentifiers"),
    .linkedFramework("Carbon"),
] + (appLinksStatically ? [] : [
    .unsafeFlags(["-Xlinker", "-objc_stubs_small"]),
    // Release only: a Debug or `swift test` link of a test bundle keeps every symbol.
    // A release test bundle gets these flags too (it links this target), and swiftpm-testing-helper
    // finds the bundle's Swift Testing runner with dlsym("main"): with only `_cmux_next_*` exported
    // it found nothing and every release suite ran 0 tests. `_mai[n]` is a pattern, so the
    // framework, which has no `main`, links as before.
    .unsafeFlags(["-Xlinker", "-exported_symbol", "-Xlinker", "_cmux_next_*",
                  "-Xlinker", "-exported_symbol", "-Xlinker", "_mai[n]", "-Xlinker", "-dead_strip"],
                 .when(configuration: .release)),
] + appOrderFileFlags + appProbeExportFlags)

let packageProducts: [Product] = [
    .library(name: "CmuxNextApp", type: appLinksStatically ? nil : .dynamic, targets: ["CmuxNextApp"]),
    .library(name: "CmuxNextFavicons", targets: ["CmuxNextFavicons"]),
    .library(name: "CmuxNextAppCore", targets: ["CmuxNextAppCore"]),
    // The remote view pipeline (rd transport, decode, presenters) alone, for a standalone viewer
    // that presents a cmux.rd/1 stream with the app's own code (a measurement harness's on-screen viewer).
    .library(name: "CmuxNextRemoteView", targets: ["CmuxNextRemoteView"]),
] + uiLayerPreviewProducts

let packageTargets: [Target] = uiLayerPreviewTargets + [
        .target(
            name: "CmuxNextAppCore",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextDaemon",
                "CmuxNextDaemonService",
                "CmuxNextLayout",
                "CmuxNextSidebar",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextApp",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // The window focus rules (cmux-focus-core) run in-process over the app FFI.
                "CCmuxAppFFI",
                "CmuxNextAccounts",
                "CmuxNextActions",
                "CmuxNextAgentActivity",
                "CmuxNextAgentCursor",
                "CmuxNextAgentCursorVisibility",
                "CmuxNextAgentIntegrations",
                "CmuxNextAgentLanes",
                "CmuxNextAgentPane",
                "CmuxNextAgentPermissions",
                "CmuxNextAgentUpdates",
                "CmuxNextAppCore",
                "CmuxNextAppHealth",
                "CmuxNextAppInstallLink",
                "CmuxNextAppTry",
                "CmuxNextApps",
                "CmuxNextBookmarks",
                "CmuxNextBridge",
                "CmuxNextBrowser",
                "CmuxNextBrowserAutomation",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserHistory",
                "CmuxNextBrowserHost",
                "CmuxNextBrowserImport",
                "CmuxNextBrowserTabs",
                "CmuxNextCLIInstall",
                "CmuxNextChecklist",
                "CmuxNextChiefMemory",
                "CmuxNextChiefViews",
                "CmuxNextChromiumRuntime",
                "CmuxNextChromiumWarmup",
                "CmuxNextCloud",
                "CmuxNextCloudUI",
                "CmuxNextCodeRouter",
                "CmuxNextCompat",
                "CmuxNextComputerUse",
                "CmuxNextComputerUsePreview",
                "CmuxNextControl",
                "CmuxNextCookieImport",
                "CmuxNextCrashReporting",
                "CmuxNextDaemon",
                "CmuxNextDaemonRecovery",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDevices",
                "CmuxNextDictation",
                "CmuxNextDiff",
                "CmuxNextErrorJournal",
                "CmuxNextFavicons",
                "CmuxNextFeedClient",
                "CmuxNextFeedback",
                "CmuxNextFiles",
                "CmuxNextFilesUI",
                "CmuxNextFloating",
                "CmuxNextFocus",
                "CmuxNextFocusUI",
                "CmuxNextGitHubViewer",
                "CmuxNextHangReports",
                "CmuxNextHibernation",
                "CmuxNextHistory",
                "CmuxNextHistoryDaemon",
                "CmuxNextHistoryPages",
                "CmuxNextHome",
                "CmuxNextHomeEngine",
                "CmuxNextHomeModel",
                "CmuxNextHostPressure",
                "CmuxNextHostPressureTunables",
                "CmuxNextHostPressureUI",
                "CmuxNextHostedChief",
                "CmuxNextIcons",
                "CmuxNextImportCards",
                "CmuxNextImportSuggestions",
                "CmuxNextKeepAwake",
                "CmuxNextKeys",
                "CmuxNextLaunchImages",
                "CmuxNextLayout",
                "CmuxNextLinkOrder",
                "CmuxNextLiveCode",
                "CmuxNextMacScreen",
                "CmuxNextMallocZone",
                "CmuxNextMobile",
                "CmuxNextMobileHost",
                "CmuxNextNotifications",
                "CmuxNextNowPlaying",
                "CmuxNextOnboarding",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextPhone",
                "CmuxNextPhoneAccess",
                "CmuxNextPopups",
                "CmuxNextProcessEnvironment",
                "CmuxNextRemote",
                "CmuxNextRemoteBrowser",
                "CmuxNextRemoteFetch",
                "CmuxNextRemoteLayerPane",
                "CmuxNextRemoteLocalhost",
                "CmuxNextRemoteLocalhostService",
                "CmuxNextRemoteView",
                "CmuxNextRemoteViewSessions",
                "CmuxNextResources",
                "CmuxNextScreenshots",
                "CmuxNextServer",
                "CmuxNextServerHelper",
                "CmuxNextSessionTransfer",
                "CmuxNextSettings",
                "CmuxNextSettingsWindow",
                "CmuxNextSidebar",
                "CmuxNextSidebarActions",
                "CmuxNextSignposts",
                "CmuxNextStash",
                "CmuxNextTabs",
                "CmuxNextTaskManagerPage",
                "CmuxNextTerminal",
                "CmuxNextTerminalComments",
                "CmuxNextTerminalFind",
                "CmuxNextTerminalGeometry",
                "CmuxNextTerminalSharing",
                "CmuxNextUpdatedCard",
                "CmuxNextUpdater",
                "CmuxNextVSCodeServer",
                "CmuxNextWakeups",
                "CmuxNextWebUpdates",
                "CmuxNextWindowRules",
                "CmuxNextWorkspaceNaming",
                "CmuxNextWorkspaceRepair",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxAgentCursor", package: "CmuxAgentCursor"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                // The free tier's App Attest provider is composed here (cx-ds09i).
                .product(name: "CmuxAppAttest", package: "CmuxAppAttest"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings,
            linkerSettings: appFrameworkLinkerSettings,
            // The FFI wire types cmux-tui/bindings/codegen/swift_ffi/workspace_creation.json lists, generated from the
            // Rust crate cmux-app-workspace-creation by every build (never committed, RFD 0048).
            plugins: [
                .plugin(name: "WindowRulesWireTypesPlugin"),
            ]
        ),
        // macOS notification banners (moved out of CmuxNextApp/Notifications): the system
        // notifier (UNUserNotificationCenter, its banner categories and permission) and the
        // Needs you banners of tabs an agent marked (tab-attention-v1, AttentionBanners).
        .target(
            name: "CmuxNextNotifications",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Surfaces that float over every app and Space: the floating chat's per-display frames, the
        // sleepy overlay, and the agent avatars' upload store. Wiring stays in the App.
        .target(
            name: "CmuxNextFloating",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextHomeModel",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextFloatingTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDesign",
                "CmuxNextFloating",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Run a PR as This App… and Undo Last PR Run (app.try.run / app.try.undo): the palette face of the
        // bundled `cmux app try`, out of CmuxNextApp; the App only binds it with its CLI, bundle and window.
        .target(
            name: "CmuxNextAppTry",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        // Archive and Unarchive of sidebar items (plans/cmux-next/archiving-DESIGN.md): the actions
        // on the sidebar document; the App only answers `SidebarArchiveHost`.
        .target(
            name: "CmuxNextSidebarActions",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextSettings",
                "CmuxNextSettingsWindow",
                "CmuxNextSidebar",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        // The Now Playing sources (cx-ouoxo): the playing browser tab, cmux's player, other apps
        // through macOS Now Playing, the card's feed, and the New Tab page's player (AgentPane).
        .target(
            name: "CmuxNextNowPlaying",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The daemon feed client's native side (`feed-client-v1`, plans/cmux-next/feed-page.md): the
        // `feed.*` ops and change events for the app's glue, the item JSON it reads, the update
        // cards it posts and the pinned Needs you section's frame. The Feed page draws the feed.
        .target(
            name: "CmuxNextFeedClient",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // The feed push rules (cmux-feed-push-core) the approve check hashes and signs with.
                "CCmuxAppFFI",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Help > Send Feedback (`sendFeedback`): cmux Classic's feedback composer as a cmux dialog (email, message,
        // up to 10 images) and its client, which posts to cmux.com's feedback route (web/app/api/feedback).
        .target(
            name: "CmuxNextFeedback",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextFeedbackTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextFeedback",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Stash (a native OneTab, cx-rws36): Save and Close, and the Stashed Tabs page's restore and delete, on this Mac's daemon.
        // The App only answers `StashHost`.
        // The daemon history module's client (`history-v1`): visits, entries, clearing.
        .target(
            name: "CmuxNextHistoryDaemon",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextDaemon",
                "CmuxNextHistory",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextStash",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // cmux.com's Open in cmux link (cmux://apps/install?repo=…&commit=…): the CLI checks and installs;
        // this shows the consent card and runs Install only on the person's yes.
        .target(
            name: "CmuxNextAppInstallLink",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The app's native ops for the React History and Stashed Tabs pages
        // (webviews/src/pages/history, webviews/src/pages/stash): Cookie Backups (Keychain-encrypted
        // app data) and stash restore and delete with the Undo toast.
        .target(
            name: "CmuxNextHistoryPages",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextHistory",
                "CmuxNextPageContract",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Agent pane (plans/cmux-next roadmap Phase 1): hosts the React pane
        // from webviews/src/agent-session/acpmux, built into
        // Resources/agent-pane by scripts/cmux-next/build-agent-pane-web.sh,
        // and answers its versioned handshake (find or start acpmux, endpoint,
        // token, session id). Everything above the handshake is TypeScript.
        .target(
            name: "CmuxNextAgentPane",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextAgentGit",
                "CmuxNextAgentList",
                "CmuxNextAgentPanePlacement",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDictation",
                "CmuxNextErrorCapture",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextRemoteFetch",
                "CmuxNextResources",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                "CmuxNextWindowRules",
                // CCmuxAppFFI: the page frames' strict duplicate-key check (cmux-agent-pane-policy src/json_keys.rs).
                .product(name: "CmuxAppAttest", package: "CmuxAppAttest"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxPagePushBound", package: "CmuxPagePushBound"),
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
                .process("Resources/AttentionTabs.xcstrings"),
                .copy("Resources/agent-pane"),
            ],
            swiftSettings: uiSwiftSettings,
            plugins: [.plugin(name: "AgentPanePolicyPlugin")]
        ),
        .testTarget(
            name: "CmuxNextAgentPaneTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentLanes",
                "CmuxNextAgentPane",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDictation",
                "CmuxNextHomeEngine",
                "CmuxNextPages",
                "CmuxNextPagesTestSupport",
                "CmuxNextRemoteFetch",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                "CmuxNextWindowRules",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
                .product(name: "CmuxVisibleRowsTesting", package: "CmuxVisibleRows"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Where the agent pane opens things on the right of a chat (RightColumnPlacement) and
        // the subagent panes that use it: pure placement logic, out of CmuxNextAgentPane so its
        // tests build without the pane's Apple frameworks (the Linux shape below).
        // CmuxNextAgentPane re-exports it.
        .target(
            name: "CmuxNextAgentPanePlacement",
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentPanePlacementTests",
            dependencies: ["CmuxNextAgentPanePlacement"],
            swiftSettings: uiSwiftSettings
        ),
        // Pure Foundation git request, write, stage, discard, pull request, hunk, and review-thread models
        // split out of CmuxNextAgentPane so CmuxNextDiff does not pull the UI pane target.
        .target(
            name: "CmuxNextAgentGit",
            swiftSettings: daemonSwiftSettings
        ),
        // Pure Foundation JSONValue and PageProvider/PageError/PageSubscription/PageResource protocol types
        // split out of CmuxNextSettings so page targets do not pull Settings/Design.
        .target(
            name: "CmuxNextPageContract",
            dependencies: ["CmuxNextFirstPartyPages"],
            swiftSettings: daemonSwiftSettings
        ),
        // Error redaction and WebKit page console error capture split out of CmuxNextErrorJournal
        // so CmuxNextPages and CmuxNextAgentPane do not pull the journal runtime.
        .target(
            name: "CmuxNextErrorCapture",
            swiftSettings: daemonSwiftSettings
        ),
        // Dictation (the composer's mic): the on-device speech engines and
        // the session state machine. Engines are actors fed by a real-time
        // audio tap, so the module is not main-actor by default.
        .target(
            name: "CmuxNextDictation",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Icons (design/icons): the cmux icon pack and catalog generated by
        // scripts/icons/build_pack.py, the path parser and renderer, the
        // SwiftUI `Icon` view and template NSImages. A leaf: no dependencies.
        .target(
            name: "CmuxNextIcons",
            dependencies: ["CmuxNextCompat"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // CodeRouter and provider accounts (plans/cmux-next/coderouter.md):
        // presence-only detection of local sign-ins (Codex, Claude Code, API
        // keys, clouds, local servers), the /api/coderouter control-plane
        // client, the pasted-key Keychain store and the row state machine.
        .target(
            name: "CmuxNextCodeRouter",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCodeRouterTests",
            dependencies: ["CmuxNextCodeRouter"],
            swiftSettings: daemonSwiftSettings
        ),
        // The Accounts screen (Settings > Accounts, onboarding step). The App
        // supplies `AccountsServices`.
        .target(
            name: "CmuxNextAccounts",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextBrowser",
                "CmuxNextBrowserImport",
                "CmuxNextCloud",
                "CmuxNextCodeRouter",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHomeModel",
                "CmuxNextIcons",
                "CmuxNextOnboarding",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextPopups",
                "CmuxNextProcessEnvironment",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [
                .process("Localizable.xcstrings"),
                // BillingStrings (table Billing): moved from the App with Billing/ in B1.
                .process("Resources/Billing.xcstrings"),
                .process("Resources/GitHubConnection.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Browser import (onboarding step 2; data-model.md 5): source detection
        // (Chrome, Arc, Dia, Brave, Edge, Vivaldi, Helium, Chromium, Safari,
        // Firefox), parsers for bookmarks, history, open tabs and extensions,
        // and the cancellable importer. No UI, nothing main-actor.
        // A browser tab's saved history across relaunches: the writer that stores a page's
        // entries (and this Mac's engine state) with its daemon tab, and the restored pages
        // that start from it (cx-p0im9). Kept out of the App target (SW14).
        .target(
            name: "CmuxNextBrowserHistory",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextBrowserImport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: imported cookies' sync (cmux-cookie-sync; ImportCookieSync).
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            // browser-sources.json: the one browser source registry (decision
            // BOOKMARKS-IMPORT-EVERY-BROWSER I1).
            resources: [
                .copy("Resources/browser-sources.json"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // First-run onboarding window: theme and density, browser import,
        // default browser and terminal handlers, the key ideas tour. The App
        // supplies `OnboardingServices`.
        // Import Cookies from Browser for the CLI and agents (`browser.importCookies`):
        // the agent consent panel and the import. The App supplies `CookieImportHost`.
        .target(
            name: "CmuxNextCookieImport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Import suggestion cards (Home, New Tab, Settings › Import): what this Mac has that cmux
        // can bring over, found from folder listings only, the dismissals, the Chief's requests and
        // the resumable import jobs. Pure model, no UI.
        .target(
            name: "CmuxNextImportSuggestions",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextImportSuggestionsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserImport",
                "CmuxNextImportSuggestions",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The cards' center: the scan schedule, the job runner and the `import.*` actions, for
        // Settings › Import (no Home or New Tab suggestion). The App supplies `ImportCardsHost`.
        .target(
            name: "CmuxNextImportCards",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextImportSuggestions",
                "CmuxNextProcessEnvironment",
                "CmuxNextSettings",
                "CmuxNextWakeups",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextOnboarding",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextAgentIntegrations",
                "CmuxNextBrowser",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextImportSuggestions",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentCursorKit", package: "CmuxAgentCursorKit"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The agent question card (plans/cmux-next/agent-questions.md): one
        // AppKit view and layout for Home rows, agent panes and the UI Gallery.
        // The launch window's connecting and failure screen with Retry Now and
        // Restart cmux-tui (cx-jniyz.1).
        .target(
            name: "CmuxNextDaemonRecovery",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Agent permission requests (plans/cmux-next/agent-permissions-DESIGN.md): the request
        // store, the reason check, computer use onboarding flow, the card, panel and mock TCC probe.
        .target(
            name: "CmuxNextAgentPermissions",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentPermissionsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPermissions",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Header-only: the Screenshots pane's C ABI (cmux-screenshots); CCmuxAppFFI links the symbols.
        .target(name: "CCmuxScreenshots"),
        // The link order probe (include/CmuxNextLinkOrder.h): empty unless a CMUX_LINK_ORDER_PROBE build.
        .target(name: "CmuxNextLinkOrder"),
        // Chromium's EarlyMallocZoneRegistration, run first thing in main.
        .target(name: "CmuxNextMallocZone"),
        // QuartzCore's CALayerHost, declared for a typed call (layer-hosted Chromium pages).
        .target(name: "CmuxNextRemoteLayer", linkerSettings: [.linkedFramework("QuartzCore")]),
        // Any-content panes (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md): a helper process's Core Animation
        // context in a pane, the pane's input forwarded to it, and its crash, hang and empty states.
        .target(
            name: "CmuxNextRemoteLayerPane",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDevices",
                "CmuxNextRemoteLayer",
                "CmuxNextScreenshots",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxRemoteLayerKit", package: "CmuxRemoteLayerKit"),
                .product(name: "CmuxRemoteLayerWire", package: "CmuxRemoteLayerKit"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The Home models (design/home.md): the types, tunables and strings that code outside the
        // Home views reads (the engine, the App's HomeService, the Chief views, the sidebar's Chief),
        // apart from the AppKit views so those can go without them.
        .target(
            name: "CmuxNextHomeModel",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDesignTokens",
                "CmuxNextIcons",
                .product(name: "CmuxChiefList", package: "CmuxChiefList"),
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Home (plans/cmux-next/home.md section 3): the native conversation
        // renderer (paged window, prefix-sum layout, background raster,
        // render-server send motion), the conversation list and composer.
        .target(
            name: "CmuxNextHome",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDictation",
                "CmuxNextHomeModel",
                "CmuxNextIcons",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
                .product(name: "MessagesLabHome", package: "CmuxMessagesLab"),
                .product(name: "MessagesLabSidebar", package: "CmuxMessagesLab"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Home engine (moved out of CmuxNextApp/Home): the Home sources (daemon, Cloud,
        // router), the Chief brain host, migration and sidebar models, and the Home
        // string catalog. No AppServices; the App's HomeService wires it.
        .target(
            name: "CmuxNextHomeEngine",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHome",
                "CmuxNextHomeModel",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextWakeups",
                "CmuxNextWindowRules",
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings,
            // The cmux-home-rules request and reply types cmux-tui/bindings/codegen/swift_ffi/home_rules.json lists,
            // generated from the Rust crate by every build (never committed, RFD 0048).
            plugins: [
                .plugin(name: "HomeRulesWireTypesPlugin"),
            ]
        ),
        // The Cloud Home source over a fake daemon client (no daemon, no app): the server
        // choice's lease, Cloud attachments, and pin and mute of Cloud conversations.
        .testTarget(
            name: "CmuxNextHomeEngineTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHome",
                "CmuxNextHomeEngine",
                "CmuxNextHomeModel",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Hosted Chief (Lawrence 2026-10-19): the Hosted Chief is the default Chief in Home;
        // the one-time copy of this Mac's Chief into it, its brain check, the cloud Chief
        // models, the Chief switch and the plan of which paired servers to reach (ServerReachPlan,
        // moved out of CmuxNextApp). No AppServices; the App's HomeService and ServerReachService wire it.
        .target(
            name: "CmuxNextHostedChief",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextHomeEngine",
                "CmuxNextRemote",
                .product(name: "CmuxChiefList", package: "CmuxChiefList"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Daemon service (moved out of CmuxNextApp): one machine's cmux-tui daemon
        // connection and its command funnels, the frame batcher, the Refusals and
        // Cloud strings it shows, and a machine's files for a file page (RemoteFilePageFiles,
        // over CmuxNextFiles' FilePageFiles). No AppServices; the App sets `DaemonService.launchMark`.
        .target(
            name: "CmuxNextDaemonService",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextFiles",
                "CmuxNextFirstPartyPages",
                "CmuxNextLayout",
                "CmuxNextTerminalFind",
                "CmuxNextWakeups",
                "CmuxNextWindowRules",
                .product(name: "CmuxUpdater", package: "CmuxUpdater"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // AppKit overlays of keys (moved out of CmuxNextApp/Focus): the shortcut hint
        // overlay and its capture waiter, the which-key controller, overlay, rows and
        // the WhichKey strings. The key rules and key delivery stay in the
        // App; the focus state machine is CmuxNextFocus.
        // The window focus machine (plans/cmux-next/focus.md section 4): the
        // read view of the focus state, its events, effects and topology,
        // and FocusMachine, the typed C ABI of cmux-focus-core (the state
        // and rules live in Rust; cx-8w027.2). No AppKit, no app imports.
        .target(
            name: "CmuxNextFocus",
            dependencies: appFFIDependency,
            swiftSettings: daemonSwiftSettings
        ),
        // The focus machine's own tests (no app, no AppKit): they build and run on Linux too.
        .testTarget(
            name: "CmuxNextFocusTests",
            dependencies: ["CmuxNextFocus"],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextWindowRules",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDaemon",
            ],
            swiftSettings: daemonSwiftSettings,
            // The FFI's request and reply types cmux-tui/bindings/codegen/swift_ffi/window_rules.json lists,
            // generated from the Rust crate cmux-window-rules by every build (never committed, RFD 0048).
            plugins: [
                .plugin(name: "WindowRulesWireTypesPlugin"),
            ]
        ),
        .target(
            name: "CmuxNextFocusUI",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextSignposts",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Computer Use's app-side models: the embedded cmux Remote (whose worker hosts the cmux
        // Computer Use engine) and the live sessions the File menu acts on, and the signed helper
        // launch the Screen Sharing helper uses (SignedHelperLaunch). Setup (ComputerUseSetup) stays in the App.
        .target(
            name: "CmuxNextComputerUse",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // A shared terminal's sizing as its view shows it (the dimensions chip, Connected Devices): the
        // daemon's size state mapped for the terminal view, the terminal.connectedDevices action, and this
        // Mac's Terminal Size When Shared setting handed to the popover.
        .target(
            name: "CmuxNextTerminalSharing",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDevices",
                "CmuxNextSettings",
                "CmuxNextTerminal",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Computer Use's live preview in the surface its agent runs in (ComputerUsePreviewRouter):
        // the daemon's `computer-use-preview` events to the agent chat's or the terminal pane's card.
        .target(
            name: "CmuxNextComputerUsePreview",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextSettings",
                "CmuxNextTerminal",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Resource usage for hover cards and `resources` (CPU and memory per
        // tab, per workspace, shared processes apart). Pure aggregation and a
        // sampler that runs only while a card is open.
        // History (plans/cmux-next/history.md): the location trail, merged
        // history entries, search, agent sessions from the session journal,
        // the per-profile page visit log (SQLite), and the cmux://history page.
        .target(
            name: "CmuxNextHistory",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesignTokens",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // DNS-pinned HTTPS fetches for untrusted page-selected resources. Shared by browser
        // favicons, markdown remote images, and Agent reply media without coupling their domains.
        .target(
            name: "CmuxNextRemoteFetch",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // React pages (plans/cmux-next/react-pages.md): one WKWebView host, one cmux-page://<id>/
        // origin per page, the cmuxPage bridge and the page router. Pages ship as one self-contained
        // index.html each under Resources/pages (scripts/cmux-next/build-pages-web.sh). Also this
        // Mac's files for the file pages (LocalFilePageFiles, FileChangeWatch; CmuxNextFiles' types).
        .target(
            name: "CmuxNextPages",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextErrorCapture",
                "CmuxNextFirstPartyPages",
                "CmuxNextPageContract",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [.copy("Resources/pages"), .process("Localizable.xcstrings")],
            swiftSettings: uiSwiftSettings
        ),
        // The one test double of PageChromiumPage / PageChromiumHosting, for every test target
        // that shows a page in Chromium: a protocol change edits one fake, compiled by the
        // protocol's own tests (a private copy in CmuxNextAgentPaneTests broke the test build).
        .target(
            name: "CmuxNextPagesTestSupport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPagesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextFirstPartyPages",
                "CmuxNextFocus",
                "CmuxNextHistoryPages",
                "CmuxNextPages",
                "CmuxNextPagesTestSupport",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Settings > Agents > Agent integrations: the coding-agent hooks the bundled CLI
        // installs (`cmux agent hook`). The App supplies the CLI's location.
        .target(
            name: "CmuxNextAgentIntegrations",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextProcessEnvironment",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentIntegrationsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentIntegrations",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Bookmarks (plans/cmux-next/bookmarks.md): the tree per browser
        // profile mirrored from the home daemon, the client of its routed
        // `bookmarks.*` ops (file import/export, search, rank), the local
        // file store, the cmux://bookmarks React page's host, the bookmarks
        // bar and the edit bubble.
        .target(
            name: "CmuxNextBookmarks",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextWakeups",
                "CmuxNextWindowRules",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Agent cursor (plans/cmux-next/agent-cursor.md, R130): maps published
        // automation.input events through the live layout to cursor commands
        // for the window overlay, drawn by the shared agent cursor
        // (Packages/Shared/CmuxAgentCursorKit, the one Computer Use draws).
        .target(
            name: "CmuxNextAgentCursor",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentCursorVisibility",
                .product(name: "CmuxAgentCursor", package: "CmuxAgentCursor"),
                .product(name: "CmuxAgentCursorKit", package: "CmuxAgentCursorKit"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Session transfer (cx-yxmkh): the values another local cmux build
        // hands over, the Move Sessions picker as data and its toast text.
        // Pure; the App discovers peers and moves sessions.
        .target(
            name: "CmuxNextSessionTransfer",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextPageContract",
            ],
            resources: [.process("Resources/Localizable.xcstrings")],
            swiftSettings: uiSwiftSettings
        ),
        // Agent cursor visibility (agent-cursor.md section 3, decisions
        // CURSOR-HIDDEN/SHOW/SCREENS): a value snapshot sent to the Rust rules
        // (cmux-focus-core, the typed `cmux_agent_cursor_visibility` of the app
        // FFI), replayed from schemas/agent-cursor-visibility/vectors.json.
        .target(
            name: "CmuxNextAgentCursorVisibility",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Workspace naming (hq#1957): the name a workspace made from a moved tab
        // takes, and the name a default-named workspace takes from its front tab
        // (live label, or variant B's one-time rename). Pure rules; the App
        // supplies its browser pages, New Tab pages and the rename command.
        .target(
            name: "CmuxNextWorkspaceNaming",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesignTokens",
            ],
            resources: [.process("Resources/WorkspaceNaming.xcstrings")],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextWorkspaceNamingTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBridge",
                "CmuxNextDaemon",
                "CmuxNextSidebar",
                "CmuxNextWorkspaceNaming",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Phone tabs (plans/cmux-next/phone.md): simulators through simctl, real
        // iPhones through devicectl, recordings and feedback clips. No daemon,
        // no UI framework beyond AppKit; the App supplies the page and the sink. The rules
        // (tool output parsing, key usages, touches, adb calls) are cmux-phone-core's, over CCmuxAppFFI.
        .target(
            name: "CmuxNextPhone",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            resources: [.process("Localizable.xcstrings")],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPhoneTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextPhone",
            ],
            resources: [.copy("Fixtures")],
            swiftSettings: daemonSwiftSettings
        ),
        // Files (u2360, plans/finder-parity/PARITY.md): the Finder-parity file browser's core.
        // Off-main getattrlistbulk listing, Finder name order, FSEvents per item, file
        // operations with conflict answers and Undo, and the pane model. No AppKit; the
        // Screenshots pane and the Files pane both read folders through it.
        .target(
            name: "CmuxNextFiles",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: the files lister client (cmux-app-ffi src/files_lister.rs).
                "CCmuxAppFFI",
                "CmuxNextCompat",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextFilesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextFiles",
                "CmuxNextTestSupport",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The Files pane's AppKit views over CmuxNextFiles: list (NSTableView), icons
        // (NSCollectionView), columns (NSBrowser), path bar, Quick Look, drag in and out,
        // the shared icon and thumbnail cache. The App hosts it as an internal page.
        .target(
            name: "CmuxNextFilesUI",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextFiles",
                "CmuxNextSettings",
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Comment… on a terminal selection (comment-threads-v1): the card over a terminal that shows
        // its comment threads and the agent's replies, and the per-host thread models (CmuxNextDiff).
        .target(
            name: "CmuxNextTerminalComments",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDiff",
                "CmuxNextTerminal",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Keep awake (sessions.keepAwake): one idle-sleep hold for the Keep Mac Awake
        // action, working local agents and (sessions.keepAwakeForCommands) long terminal
        // commands, released on battery unless the user chose Always. IOKit's power-source
        // notification and one deadline from the Rust command rule, no polling.
        // Each window's last frame for the next launch's stage 0: the capture, published into the
        // launch image store (cmux-launch-image) on the Rust schedule; the app hands it its windows.
        .target(
            name: "CmuxNextLaunchImages",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextKeepAwake",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextKeepAwakeTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextKeepAwake",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Safe keys (design/settings-keys.md): an agent's `cmux keys request` (control method
        // `keys.request`) waits in memory for the person, behind one banner; Settings > Keys answers
        // it and lists the keys `cmux keys ls` reports. A value goes only to the bundled
        // `cmux keys put` on stdin. The App constructs ``KeyRequests`` once and routes to it.
        .target(
            name: "CmuxNextKeys",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextPageContract",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextKeysTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextKeys",
                "CmuxNextPageContract",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Host pressure (cmuxterm-hq#2995): the shared host budget's verdict (acpmux's
        // `host_pressure`, else the same formula locally) as a level that does not flicker.
        // The memory pressure dispatch source, plus one 15 s timer for load and swap.
        .target(
            name: "CmuxNextHostPressure",
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHostPressureTests",
            dependencies: ["CmuxNextHostPressure"],
            swiftSettings: daemonSwiftSettings
        ),
        // Host pressure's Debug Settings tunables (forced level, indicator style, thresholds). They
        // read the design tokens, so they stay out of CmuxNextHostPressure, which builds on Linux.
        .target(
            name: "CmuxNextHostPressureTunables",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDesignTokens",
                "CmuxNextHostPressure",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Host pressure's gauges (RFD 0182 B10): the one view that draws every pressure the verdict
        // carries (cmux-host-budget `gauges.rs` computes them), out of CmuxNextApp; the popover places it.
        .target(
            name: "CmuxNextHostPressureUI",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextHostPressure",
                "CmuxNextHostPressureTunables",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        // VS Code (Inline): the one `serve-web` server on 127.0.0.1 behind Open Folder in VS Code
        // (Inline) and Stop/Restart VS Code Inline Server. The App opens its URL in a browser tab.
        .target(
            name: "CmuxNextVSCodeServer",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextVSCodeServerTests",
            dependencies: ["CmuxNextVSCodeServer"],
            swiftSettings: daemonSwiftSettings
        ),
        // Chromium warm start: maps the framework and runs CefInitialize and the
        // spare window at idle moments once a Chromium tab is likely. The App
        // supplies the signals (AppServices+Chromium).
        // Chromium on demand (plans/cmux-next/bundle-size-DESIGN.md section 6):
        // download, verify and install the pinned Chromium runtime pack. A leaf
        // service: Foundation, Security, Network and CryptoKit only; the App
        // feeds its state to CmuxNextBrowser's CEFRuntimeSource.
        .target(
            name: "CmuxNextChromiumRuntime",
            dependencies: [.product(name: "CmuxEgress", package: "CmuxEgress")],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextChromiumRuntimeTests",
            dependencies: ["CmuxNextChromiumRuntime"],
            swiftSettings: daemonSwiftSettings
        ),
        // Browser tabs (the App's browser tab domain, moved out leaf-first): the engine a new tab
        // gets, where it goes and whether its browser data can be recorded. The App composes it.
        .target(
            name: "CmuxNextBrowserTabs",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextChromiumWarmup",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextChromiumWarmupTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextChromiumWarmup",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Settings > Accounts > Phone Access: the Cloud workspace copy (phone.cloudReplica)
        // and the Mobile Pairing page's state. The App supplies the account.
        .target(
            name: "CmuxNextPhoneAccess",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPhoneAccessTests",
            dependencies: ["CmuxNextPhoneAccess"],
            swiftSettings: uiSwiftSettings
        ),
        // Browser popup panels: sized `window.open` popups (OAuth, payment) and
        // extension popup windows over their opener's window. The App routes page intents.
        .target(
            name: "CmuxNextPopups",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowser",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPopupsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowser",
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextPopups",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The one owner of what happens to a workspace with no pane: a last-tab
        // close closes it, a lost terminal is refilled. The App supplies the
        // daemon's create and close (`EmptyWorkspaceRepair(daemon:)`).
        .target(
            name: "CmuxNextWorkspaceRepair",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextWorkspaceRepairTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDaemon",
                "CmuxNextWorkspaceRepair",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Agent activity (plans/cmux-next/computer-use.md section 7): the
        // pane listing computer use sessions on every machine, their
        // screenshot timeline and user controls. A projection: the CUA host
        // owns every session; the App supplies the source.
        .target(
            name: "CmuxNextAgentActivity",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
                .copy("Resources/agent-activity"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The ABI-3 list client wrapper and its byte transport. This target owns the C handle;
        // the sidebar target consumes its changes without linking the app target.
        .target(
            name: "CmuxNextAgentList",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The thumbnail grid: tiles, the thumbnail cache, drag out, drop reading, Quick Look and the
        // command menu. It reads and changes no files (CmuxNextFiles does). System frameworks only.
        .target(
            name: "CmuxNextFileGrid",
            dependencies: ["CmuxNextCompat"],
            resources: [
                .process("Resources/Localizable.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The Screenshots pane (cmux://screenshots): macOS and screenshot-tool folders, live.
        .target(
            name: "CmuxNextScreenshots",
            // CCmuxScreenshots declares the pane's rules (cmux-screenshots), CCmuxAppFFI links them.
            // Wakeups: ScreenshotMask waits out a window's frames on a DemandTimer.
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CCmuxScreenshots",
                "CmuxNextCompat",
                "CmuxNextFileGrid",
                "CmuxNextFiles",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextScreenshotsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextFileGrid",
                "CmuxNextFiles",
                "CmuxNextScreenshots",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The built-in Memory Inspector (plans/cmux-next/memory-inspector-native-DESIGN.md):
        // one Chief's memory read and changed through a ChiefMemorySource (the app's goes
        // over its daemon connection); model and SwiftUI view, no daemon or AppKit types.
        .target(
            name: "CmuxNextChiefMemory",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextChiefMemoryTests",
            dependencies: ["CmuxNextChiefMemory"],
            swiftSettings: uiSwiftSettings
        ),
        // The GitHub page (webviews/src/pages/github): a pull request link clicked in a chat shows
        // natively from the app's pull request cache, with its diff in the diff viewer. The App
        // places its tab and opens what it asks to (GitHubPageTab).
        .target(
            name: "CmuxNextGitHubViewer",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextSettings",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextGitHubViewerTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextDaemon",
                "CmuxNextGitHubViewer",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The Chief view gallery (webviews/src/pages/chief-views): the page's provider over the
        // agent lanes, terminal hook agents, the CI fleet dashboard and GitHub search, its Debug
        // Settings toggle and strings. The App passes its machines and navigation (ChiefViewsHost).
        .target(
            name: "CmuxNextChiefViews",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentActivity",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHomeModel",
                "CmuxNextPageContract",
                "CmuxNextPages",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextChiefViewsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentActivity",
                "CmuxNextChiefViews",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The acpmux watch feed (turn states and lanes), the sidebar's top items (Lanes, cx-v9k2f), its Chief item
        // (with its App Store card, Chief in Sidebar) and the Chief's tools in the docked Home's tab row.
        .target(
            name: "CmuxNextAgentLanes",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentActivity",
                "CmuxNextAgentPane",
                "CmuxNextApps",
                "CmuxNextBridge",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHistory",
                "CmuxNextHome",
                "CmuxNextHomeModel",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextPalette",
                "CmuxNextSidebar",
                "CmuxNextTabs",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // App platform (plans/cmux-next/app-platform.md): the cmux-app.json
        // model, the scene store and native renderer, the JavaScriptCore
        // prototype engine (DEV) that runs the engine-neutral runtime synced
        // from cmux-tui/crates/cmux-app-host by
        // scripts/cmux-next/sync-app-runtime.sh, the prototype app registry
        // and the App Store window. The App supplies the operation sink.
        .target(
            name: "CmuxNextApps",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: the system calendar ops' rules (cmux-app-ffi src/system_calendar.rs).
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"),
                .copy("Resources/AppPlatform"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAppsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextApps",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextPages",
                "CmuxNextPagesTestSupport",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The workspace checklist's strings (the Todo page and its refusals), kept out of the App.
        // Not main-actor by default: Xcode 26.4 generates the catalog's string symbols with a
        // `private let resourceBundle = Bundle.module` that a `nonisolated let` reads, which is an
        // error ("main actor-isolated default value in a nonisolated context") under
        // .defaultIsolation(MainActor.self). Everything here is nonisolated already.
        .target(
            name: "CmuxNextChecklist",
            dependencies: ["CmuxNextCompat"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Remote desktop pane (plans/cmux-next/remote-desktop.md section 7):
        // VideoToolbox decode, presenter variants, chrome A, input capture and
        // a VideoToolbox mock host. Transport neutral. The App shows it in
        // `remote_view` tabs (cmux://remote-view records, development builds).
        .target(
            name: "CmuxNextRemoteView",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            exclude: ["README.md"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The live part of a remote_view tab (DEV builds): the mock desktop,
        // the rd debug host, and `via=vnc` (CmuxVNC as the pane's frame source
        // and input sink, the Keychain sign-ins and the sign-in sheet).
        .target(
            name: "CmuxNextRemoteViewSessions",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextRemoteBrowser",
                "CmuxNextRemoteView",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxVNC", package: "CmuxVNC"),
                .product(name: "CmuxVNCDemoServer", package: "CmuxVNC"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Mac Screen tabs: another Mac's screen over a CmuxScreenKit stream
        // (WebRTC video, input on data channels), the pairing home page and
        // Share This Mac. Input capture comes from CmuxNextRemoteView.
        .target(
            name: "CmuxNextMacScreen",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextAgentActivity",
                "CmuxNextBrowserCore",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextComputerUse",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDevices",
                "CmuxNextPhone",
                "CmuxNextRemoteView",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxScreenKit", package: "CmuxScreenKit"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The device hub (docs/device-hub/PROTOCOL.md): this device's Secure
        // Enclave identity, the device-signed HTTP client, the User DO socket,
        // relay secret sealing and the DeviceHub model the UI reads. No UI.
        .target(
            name: "CmuxNextDevices",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings,
            plugins: ["DeviceGlyphGeneratorPlugin"]
        ),
        .testTarget(
            name: "CmuxNextDevicesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDevices",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextRemoteViewTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextRemoteView",
                "CmuxNextRemoteViewSessions",
                "CmuxNextTestSupport",
                .product(name: "CmuxVNC", package: "CmuxVNC"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The Mac Screen against cmux-rd-proto's golden app lines (cmux rd serve|connect stdout).
        .testTarget(
            name: "CmuxNextMacScreenTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextComputerUse",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextDevices",
                "CmuxNextFocusUI",
                "CmuxNextMacScreen",
                "CmuxNextPageContract",
                "CmuxNextRemoteView",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxScreenKit", package: "CmuxScreenKit"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // An any-content pane's session against a stand-in helper (states, crash and hang handling, routes).
        .testTarget(
            name: "CmuxNextRemoteLayerPaneTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextRemoteLayerPane",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxRemoteLayerWire", package: "CmuxRemoteLayerKit"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // CmuxScreenKit's rules are Rust (cmux-rd-core screen_kit); its
        // Swift is thin wrappers over the C ABI, so its tests link
        // CCmuxAppFFI here instead of running in their own package.
        .testTarget(
            name: "CmuxScreenKitTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                .product(name: "CmuxScreenKit", package: "CmuxScreenKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Remote tab client (remote-tab.md r2): the page of a browser tab
        // whose runtime is on another machine. Decode and present come from
        // CmuxNextRemoteView; session state is the Rust client reducer.
        .target(
            name: "CmuxNextRemoteBrowser",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextMobile",
                "CmuxNextRemoteView",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // cmux server (plans/cmux-next/server.md sections 6, 9, 13, 14): the
        // menubar panel, pairing, approver sheet and health prototypes over a
        // projection of `server.status`. The App supplies the source.
        .target(
            name: "CmuxNextServer",
            // CmuxNextWakeups: the joined rows' one-shot heartbeat deadline (JoinedMachineStore aging).
            // CmuxNextPages, CmuxNextSettings: the Machines section's React page host and its provider.
            // CmuxNextActions, CmuxNextPalette: the palette's joined-machine pick (JoinedMachineStore+Palette).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextRemote",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The cmux server's privileged helper (plans/cmux-next/server.md 9.4): the XPC
        // protocol, the fixed allowlist of fixes and the same-team listener. No UI.
        .target(
            name: "CmuxNextServerHelper",
            dependencies: ["CmuxNextCompat"],
            swiftSettings: daemonSwiftSettings
        ),
        // The helper executable. The app bundle does not link it: the Xcode phase
        // "Bundle server helper" (scripts/cmux-next/bundle-server-helper.sh) compiles
        // these sources with swiftc into Contents/Resources/libexec/cmux-server-helper.
        .executableTarget(
            name: "CmuxNextServerHelperDaemon",
            dependencies: ["CmuxNextServerHelper"],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextResources",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The React Task Manager page's host side (webviews/src/pages/task-manager): its descriptor,
        // the one sampling model's lifetime, Kill Process's rule over it, and the pages' snapshot
        // stream, select and gesture-only kill. The App opens the tabs and runs the kill action.
        .target(
            name: "CmuxNextTaskManagerPage",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextResources",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Sparkle updates: channel/feed resolution, a read-only appcast probe
        // (dev builds and `updates.check`), and the update sheet.
        .target(
            name: "CmuxNextUpdater",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: the staged-update pre-warm record (cmux-update-prewarm-core) and the install gate (CCmuxUpdaterFFI).
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPageContract",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxUpdater", package: "CmuxUpdater"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            // WhatsNew: the bundled What's New documents and media
            // (scripts/whats-new/sync-app-bundle.sh copies them from whats-new/).
            resources: [
                .process("Resources/Localizable.xcstrings"),
                .copy("Resources/WhatsNew"),
                // The keys a web update pointer may be signed with (plans/cmux-next/web-ota.md).
                .copy("Resources/web-update-keys.json"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The sidebar's native update surfaces ("Updated to Nightly" card, its hover notes popover,
        // and the staged "Restart to Update" highlights popover).
        .target(
            name: "CmuxNextUpdatedCard",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextUpdater",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Live code in the app: loads a patch of the app's own Swift functions without a rebuild or
        // a relaunch, and redraws its windows (Sources/CmuxNextLiveCode/LiveCode.swift). The engine
        // is Packages/Shared/CmuxLiveCode, which the iPhone app runs in the iOS Simulator too.
        .target(
            name: "CmuxNextLiveCode",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                .product(name: "CmuxLiveCode", package: "CmuxLiveCode"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Web updates in the app (plans/cmux-next/web-ota.md): serves a signed web update from
        // a safe point and answers `updates.web.*`.
        // App health's feeds (the shared health contract): pages, renderers, the session daemon, its
        // connection and the page host tell AppHealth (Control) what they see and run the repairs
        // its Rust model asks for; the popover's card on the server cards page. The App makes it.
        .target(
            name: "CmuxNextAppHealth",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextPages",
                "CmuxNextWakeups",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextWebUpdates",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextUpdater",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Cloud machines: auth, REST client, tunnel and link processes. The
        // App turns each connected machine's link socket into a DaemonService.
        .target(
            name: "CmuxNextCloud",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextProcessEnvironment",
                "CmuxNextWakeups",
                // CloudStartCore: the Cloud start's decisions (cmux-cloud-start-core).
                // CloudMoveCLI runs cmux-tui through the daemon's ProcessRunner.
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxAuthRuntime", package: "CmuxAuthRuntime"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCloudTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextProcessEnvironment",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxAuthRuntime", package: "CmuxAuthRuntime"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextCloudUI",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextBridge",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextLayout",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextProcessEnvironment",
                "CmuxNextRemote",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCloudUITests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextBridge",
                "CmuxNextCloud",
                "CmuxNextCloudUI",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextFeedClient",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextRemote",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Machines reached over the user's own OpenSSH: destinations, the
        // `cmux-tui remote connect ssh://` link, probe, reconnect gate, the
        // pinned cmux-tui install and the remote-to-local deny policy. No UI.
        .target(
            name: "CmuxNextRemote",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextProcessEnvironment",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // App-layer mapping between daemon records and feature view models,
        // kept out of CmuxNextApp so it links in `swift test` (no GhosttyKit).
        .target(
            name: "CmuxNextBridge",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextLayout",
                // NewWorkspaceDefaultSlot reads `workspaces.newPlacement` (NewWorkspacePlacement).
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextTabs",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The first-party page table (FirstPartyPages): its own leaf so a new page recompiles its two users, not
        // every module that imports CmuxNextCompat.
        .target(
            name: "CmuxNextFirstPartyPages",
            swiftSettings: daemonSwiftSettings
        ),
        // Back-ports of newer system APIs so that cmux-next runs on macOS 14
        // (plans/cmux-next/macos-floor.md): Mutex (os_unfair_lock) and Atomic
        // (lock-free, swift-atomics) with the Synchronization API.
        .target(
            name: "CmuxNextCompat",
            dependencies: [.product(name: "Atomics", package: "swift-atomics")],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCompatTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The error journal (`cmux errors`): one bounded, deduplicated NDJSON log of the
        // app's warnings, errors, faults and crashes, written off the main actor.
        .target(
            name: "CmuxNextErrorJournal",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextErrorCapture",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextErrorJournalTests",
            dependencies: ["CmuxNextErrorJournal"],
            swiftSettings: daemonSwiftSettings
        ),
        // Always-on signpost intervals, one name catalog for Debug and Release benches
        // (plans/cmux-next/architecture-refactor-DESIGN.md section 7).
        .target(
            name: "CmuxNextSignposts",
            // Compat's Atomic: the MetricKit mirror's switch (SignpostMetricKitMirror.swift).
            dependencies: ["CmuxNextCompat"],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextSignpostsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextSignposts",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextWakeups",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The one test clock of the CmuxNext test targets (ManualClock); test targets only.
        .target(
            name: "CmuxNextWakeupsTestSupport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Install cmux CLI in PATH: the /usr/local/bin link to the bundled CLI
        // (moved out of CmuxNextApp to keep it under its size cap).
        .target(
            name: "CmuxNextCLIInstall",
            dependencies: ["CmuxNextCompat"],
            resources: [.process("Resources")],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCLIInstallTests",
            dependencies: ["CmuxNextCLIInstall"],
            swiftSettings: daemonSwiftSettings
        ),
        // The freeze gate for this process's environment writes (libghostty
        // keeps a copy of environ from ghostty_init). No dependencies.
        .target(
            name: "CmuxNextProcessEnvironment",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                .product(name: "Atomics", package: "swift-atomics"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Opt-in hang reports from NIGHTLY (plans/cmux-next/hang-reports-DESIGN.md):
        // MetricKit and watchdog inputs, redaction by allow-list, leak scan, upload.
        .target(
            name: "CmuxNextHangReports",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHangReportsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextHangReports",
                "CmuxNextTestSupport",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Crash and exception reports to Sentry (cx-urd.58): consent, channel
        // environment, release, fingerprint, scrubbing, signal handler order.
        .target(
            name: "CmuxNextCrashReporting",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CmuxSentryReporting", package: "CmuxSentryTelemetry"),
                .product(name: "Sentry-Dynamic", package: "sentry-cocoa"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The diff viewer engine (the diff page provider, sidecar, grants,
        // stores and strings). DiffPageService in the App opens and hosts it.
        .target(
            name: "CmuxNextDiff",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentGit",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextSettings",
                "CmuxNextWakeups",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        // Design's values without views: tunables, motion tokens, theme specs, settings enums
        // (plans/cmux-next/architecture-refactor-DESIGN.md slice B2). Design re-exports it.
        .target(
            name: "CmuxNextDesignTokens",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings,
            // DesignScale.generated.swift, from schemas/design-scale/design-scale.json.
            plugins: [.plugin(name: "DesignScalePlugin")]
        ),
        // Runs scripts/cmux-next/gen-design-scale-swift.py --swift-out into its work directory.
        .plugin(name: "DesignScalePlugin", capability: .buildTool()),
        .target(
            name: "CmuxNextDesign",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // cmux-motion's curves and color mix for ColorTransition (cx-3rf4z).
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDesignTokens",
                // The shared overflow button's ⋮ glyph (OverflowButton, action.more.vertical).
                "CmuxNextIcons",
                // The resize steps' signposts and flight recorder records (ResizeStepLog, PerfRecorder).
                "CmuxNextSignposts",
                "CmuxNextWakeups",
                // The native popup rail's harness marks (NativePopupRailTab).
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
                // The popups' row work meter (NativePopupContent, WebPopupRows).
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings,
            // BackdropArt.swift (the enum and titles) and BackdropArt+Entries.swift (the works' records), from art/manifest.json.
            plugins: [.plugin(name: "BackdropArtEntriesPlugin")]
        ),
        // Runs scripts/cmux-next/art/generate_backdrop_art.py --entries-out into its work directory.
        .plugin(name: "BackdropArtEntriesPlugin", capability: .buildTool()),
        // Theme derivation (Ghostty colors -> chrome tokens), contrast, live reload.
        .testTarget(
            name: "CmuxNextDesignTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextDesignTokens",
                "CmuxNextIcons",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
                .product(name: "CmuxVisibleRowsTesting", package: "CmuxVisibleRows"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextActions",
            // Wakeups: the main-thread task board, where an action run is published as a span so the
            // watchdog samples a run past its 10 ms budget (ActionBudgetMonitor). CCmuxAppFFI: the
            // action catalog (cmux-action-catalog, module CCmuxActionCatalogFFI, RustActionCatalog).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextSignposts",
                "CmuxNextWakeups",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            resources: [
                .process("AccountsActions.xcstrings"),
                .process("ActionCatalog.xcstrings"),
                .process("AgentChatMenu.xcstrings"),
                .process("AgentConfigurationActions.xcstrings"),
                .process("AppStoreActions.xcstrings"),
                .process("BookmarkActions.xcstrings"),
                .process("BrowserProfileActions.xcstrings"),
                .process("BrowserToolbarActions.xcstrings"),
                .process("CloudPortActions.xcstrings"),
                .process("DevToolsActions.xcstrings"),
                .process("Extensions.xcstrings"),
                .process("HibernationActions.xcstrings"),
                .process("HistoryActions.xcstrings"),
                .process("HangReportsActions.xcstrings"),
                .process("ImportActions.xcstrings"),
                .process("CloudSessionActions.xcstrings"),
                .process("MusicActions.xcstrings"),
                .process("LayoutActions.xcstrings"),
                .process("NewTabActions.xcstrings"),
                .process("Localizable.xcstrings"),
                .process("PageInfoActions.xcstrings"),
                .process("PhoneActions.xcstrings"),
                .process("ProfileActions.xcstrings"),
                .process("RemoteActions.xcstrings"),
                .process("ScreenActions.xcstrings"),
                .process("ServerActions.xcstrings"),
                .process("SettingsActions.xcstrings"),
                .process("SidebarSectionActions.xcstrings"),
                .process("StashActions.xcstrings"),
                .process("ShortcutRecorder.xcstrings"),
                .process("ThemeActions.xcstrings"),
                .process("WorkspaceActions.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextDaemon",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: the connection heartbeat's counting (cmux-daemon-conn-core)
                // and the launch rules (cmux-daemon-launch-core).
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextProcessEnvironment",
                "CmuxNextWakeups",
            ],
            swiftSettings: daemonSwiftSettings,
            // The request types cmux-tui/bindings/codegen/swift_app/bindings.json lists, generated from
            // cmux-tui/spec/sdk-schema.json by every build (never committed, RFD 0048), and the
            // DaemonCapability enum generated from cmux-tui/spec/gui-capabilities.json.
            plugins: [
                .plugin(name: "DaemonWireTypesPlugin"),
                .plugin(name: "DaemonCapabilitiesPlugin"),
            ]
        ),
        // Runs cmux-tui/bindings/codegen/swift_app/generate.py --out into its work directory.
        .plugin(name: "DaemonWireTypesPlugin", capability: .buildTool()),
        // Runs cmux-tui/bindings/codegen/swift_ffi/generate.py --out into its work directory.
        .plugin(name: "WindowRulesWireTypesPlugin", capability: .buildTool()),
        // Runs cmux-tui/bindings/codegen/swift_ffi/generate.py --out (home_rules.json) into its work directory.
        .plugin(name: "HomeRulesWireTypesPlugin", capability: .buildTool()),
        // Runs scripts/cmux-next/gen-daemon-capabilities.py --swift-out into its work directory.
        .plugin(name: "DaemonCapabilitiesPlugin", capability: .buildTool()),
        .testTarget(
            name: "CmuxNextDaemonTests",
            // CmuxNextCompat: the tests import it directly (Mutex); undeclared, an incremental build kept a
            // test object compiled against its older interface (an undefined Mutex.withLock symbol at link).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentList",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Links libghostty (GhosttyNextKit, whose macOS archive has the lib
        // prefix, so SwiftPM test bundles link it too).
        // CCmuxAppFFI: predictive local echo for remote shells (cmux-terminal-prediction's C ABI).
        .target(
            name: "CmuxNextTerminal",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // CCmuxAppFFI: the terminal selection rule (cmux-motion terminal_selection)
                // and predictive local echo (cmux-terminal-prediction).
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextCopyMode",
                "CmuxNextDesign",
                // VariantSwitch.terminalDigestRepair (TerminalDigestRepair).
                "CmuxNextDesignTokens",
                "CmuxNextDictation",
                "CmuxNextIcons",
                "CmuxNextProcessEnvironment",
                "CmuxNextTerminalFind",
                "CmuxNextTerminalGeometry",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentCursorKit", package: "CmuxAgentCursorKit"),
                .product(name: "CmuxGhosttyKit", package: "CmuxGhosttyKit"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Terminal tests that need only TerminalSession (the TextBox composer), without the
        // whole App build. libghostty needs libc++, as in CmuxNextAppTests.
        .testTarget(
            name: "CmuxNextTerminalTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextDictation",
                "CmuxNextSignposts",
                "CmuxNextTerminal",
                "CmuxNextTerminalFind",
                "CmuxNextTerminalGeometry",
                "CmuxNextTestSupport",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings,
            linkerSettings: [.linkedLibrary("c++")]
        ),
        // Pure grid-geometry policy for terminal surfaces (which grid a
        // mirror renders, which grid it reports). No GhosttyKit, so it has
        // tests; CmuxNextTerminal applies it to the live surface.
        .target(
            name: "CmuxNextTerminalGeometry",
            swiftSettings: uiSwiftSettings
        ),
        // The terminal find bar's state and search flow (count, next/previous,
        // reveal, close). No GhosttyKit, so it has tests; CmuxNextTerminal
        // wires it to Ghostty's search bindings and draws the bar. No default
        // main-actor isolation: its value types are test arguments, which
        // Swift Testing builds off the main actor.
        .testTarget(
            name: "CmuxNextTerminalGeometryTests",
            dependencies: ["CmuxNextTerminalGeometry"],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextTerminalFind",
            swiftSettings: daemonSwiftSettings
        ),
        // Copy mode's vim key table and cursor-box geometry. No GhosttyKit;
        // CmuxNextTerminal drives Ghostty's keyboard-copy API.
        .target(
            name: "CmuxNextCopyMode",
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextTabs",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextIcons",
                "CmuxNextResources",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextSidebar",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPages",
                "CmuxNextResources",
                "CmuxNextSettings",
                "CmuxNextSignposts",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings,
            // The FFI wire types cmux-tui/bindings/codegen/swift_ffi/sidebar.json lists, generated from the Rust
            // crate cmux-layout-reducer by every build (never committed, RFD 0048).
            plugins: [
                .plugin(name: "WindowRulesWireTypesPlugin"),
            ]
        ),
        .testTarget(
            name: "CmuxNextSidebarTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextIcons",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
                .product(name: "CmuxVisibleRowsTesting", package: "CmuxVisibleRows"),
            ],
            exclude: ["Fixtures"],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextPalette",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextSignposts",
                // CmuxNextWakeups: the resting preview's DemandTimer.
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
            ],
            resources: [
                .process("Localizable.xcstrings"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPaletteTests",
            // CmuxTheme: PaletteScopeChipContrastTests derives theme tokens.
            // CmuxNextActions: the tests import it. A target that reads a module only through another target's
            // list is not compiled again when that module's interface changes, and its old objects then fail the link.
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextPalette",
                "CmuxNextTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextLayout",
            // CCmuxAppFFI: the keyboard resize and pane close rules (cmux-layout-reducer shown_resize, pane_close).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextWakeups",
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Browser tab hibernation policy (Memory Saver): which hidden pages freeze or are
        // discarded and when, from facts the App's BrowserHibernation coordinator feeds it
        // (plans/cmux-next/tab-lifecycle.md). Pure values; no engine, no I/O.
        .target(
            name: "CmuxNextHibernation",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextSettings",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The browser's engine-neutral half: tab and engine values, intents, capability protocols, omnibox
        // and page-info models; no views, no engine (plans/cmux-next/architecture-refactor-DESIGN.md
        // section 8). CmuxNextBrowser depends on it and re-exports it.
        .target(
            name: "CmuxNextBrowserCore",
            // CCmuxAppFFI: the typed address-bar policy and Chromium page routes (cmux-url-input).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextBrowser",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextRemoteFetch",
                "CmuxNextRemoteLayer",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            // The CEF shim's C header: its SHA-256 is the shim ABI identity
            // (CEFShimABI, scripts/cmux-next/build-cef-shim.sh).
            resources: [.copy("CEF/Shim/cmux_cef_shim.h"), .process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        // Favicon state owned by the browser chrome. The App supplies the loader and keeps
        // its AppServices extensions in CmuxNextApp; this leaf is also consumable by the
        // read-only UI host without pulling in the app composition root.
        .target(
            name: "CmuxNextFavicons",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBrowserTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowser",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextCookieImport",
                "CmuxNextCrashReporting",
                "CmuxNextDesign",
                "CmuxNextFavicons",
                "CmuxNextIcons",
                "CmuxNextPages",
                "CmuxNextRemoteFetch",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The WebKit driver for the Rust browser host (plans/cmux-next/browser-host.md).
        .target(
            name: "CmuxNextBrowserAutomation",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                // the driver's rules: params, deadlines, tab place, frame tree (cmux-browser-rules)
                "CCmuxAppFFI",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBrowserAutomationTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserAutomation",
                "CmuxNextBrowserCore",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // The app's provider bridge to the browser host (plans/cmux-next/browser-host.md, step c3).
        .target(
            name: "CmuxNextBrowserHost",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserAutomation",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBrowserHostTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowserAutomation",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserHost",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextRemoteLocalhost",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            resources: [.process("Resources")],
            swiftSettings: daemonSwiftSettings
        ),
        // Browser tabs' remote localhost (routes, the proxy's daemon tunnels,
        // badges), Set Workspace Localhost and chat machine sign-in. The App supplies the
        // machines, browser page creation and Workbench placement.
        .target(
            name: "CmuxNextRemoteLocalhostService",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserCore",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextRemoteLocalhost",
                "CmuxNextWakeups",
            ],
            resources: [.process("Resources")],
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextSettings",
            // CCmuxAppFFI: cmux-next.json's reads in Rust (cmux-config's app_ops, module
            // CCmuxSettingsFFI, SettingsRust).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextPageContract",
                "CmuxNextWakeups",
            ],
            // Localizable.xcstrings.d is the Localizable table, one file per key: StringCatalogsPlugin builds the table.
            exclude: ["Localizable.xcstrings.d"],
            swiftSettings: daemonSwiftSettings,
            // The generated Schema Swift files (Schema/<name>.generated.swift), from schemas/settings (RFD 0048).
            plugins: [.plugin(name: "SettingsSchemaPlugin"), .plugin(name: "StringCatalogsPlugin")]
        ),
        // Runs scripts/cmux-next/gen-agent-pane-policy-swift.py --swift-out into its work directory.
        .plugin(name: "AgentPanePolicyPlugin", capability: .buildTool()),
        // Runs scripts/cmux-next/gen-settings-sources.py --swift-out into its work directory.
        .plugin(name: "SettingsSchemaPlugin", capability: .buildTool()),
        // Runs scripts/cmux-next/string_catalogs.py build-target: a target's <Table>.xcstrings.d directories (one file
        // per key, so two PRs adding strings never conflict) into <Table>.xcstrings in its work directory.
        .plugin(name: "StringCatalogsPlugin", capability: .buildTool()),
        .testTarget(
            name: "CmuxNextSettingsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextDesignTokens",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Writes schemas/settings/settings-schema.json and docs/mdm from CmuxNextSettings alone, so
        // scripts/cmux-next/regenerate-settings-exports.sh needs no test bundle (any test target that
        // fails to compile used to hold every settings export back). Not linked into the app.
        .executableTarget(
            name: "CmuxNextSettingsExport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextSettings",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .target(
            name: "CmuxNextSettingsWindow",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextIcons",
                "CmuxNextPalette",
                "CmuxNextSettings",
                "CmuxNextWakeups",
            ],
            // Localizable.xcstrings.d is the Localizable table, one file per key: StringCatalogsPlugin builds the table.
            exclude: ["Localizable.xcstrings.d"],
            swiftSettings: uiSwiftSettings,
            plugins: [.plugin(name: "StringCatalogsPlugin")]
        ),
        .target(
            name: "CmuxNextControl",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextProcessEnvironment",
                "CmuxNextSettings",
                // SignpostTally (perf.record) and the flight recorder's `debug.perf` (PerfControl).
                "CmuxNextSignposts",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            ],
            resources: [
                .process("Localizable.xcstrings"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextControlTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextCrashReporting",
                "CmuxNextDaemon",
                "CmuxNextSettings",
                "CmuxNextSignposts",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // Settings and palette agent CLI updates (moved out of CmuxNextApp/AgentHarnesses):
        // the shared registry handler, owner routes, intents and terminal outcomes.
        .target(
            name: "CmuxNextAgentUpdates",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDaemon",
            ],
            swiftSettings: uiSwiftSettings
        ),
        // Test-only: every exit() of the test process prints its stack, and in swiftpm-testing-helper
        // the main run loop survives being stopped at its outermost run, whose return would end the
        // whole test run through swift_task_asyncMainDrainQueue's exit(0) (TestProcessExitTests).
        // Never in xctest, which runs its own main (XCTestPhaseTests).
        .target(
            name: "CmuxNextTestExitTrace",
            path: "Tests/Support/CmuxNextTestExitTrace",
            linkerSettings: [.linkedFramework("CoreFoundation")]
        ),
        // Helpers test targets share, linked into no product: FrameBudgetCalibration, which
        // scales a main-thread frame budget to the runner a suite runs on. CmuxNextTestExitTrace
        // holds the window census `.closesItsWindows` reads, so every target that has the trait links it.
        // The design settings singleton's guard for tests that change it (`.designSettingsHeld`).
        .target(
            name: "CmuxNextDesignTestSupport",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDesign",
                "CmuxNextTestSupport",
            ],
            path: "Tests/CmuxNextDesignTestSupport",
            swiftSettings: uiSwiftSettings
        ),
        .target(
            name: "CmuxNextTestSupport",
            dependencies: ["CmuxNextTestExitTrace"],
            path: "Tests/CmuxNextTestSupport",
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextLayoutTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextLayout",
                "CmuxNextTerminalGeometry",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextTabsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextDesignTokens",
                "CmuxNextIcons",
                "CmuxNextResources",
                "CmuxNextTabs",
                "CmuxNextTestSupport",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextUpdaterTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextUpdater",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxUpdater", package: "CmuxUpdater"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBridgeTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentLanes",
                "CmuxNextAppCore",
                "CmuxNextBridge",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextHibernation",
                "CmuxNextIcons",
                "CmuxNextLayout",
                "CmuxNextResources",
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextTabs",
                "CmuxNextTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHomeTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextHome",
                "CmuxNextHomeModel",
                "CmuxNextTestSupport",
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
                .product(name: "MessagesLabHome", package: "CmuxMessagesLab"),
                .product(name: "MessagesLabSidebar", package: "CmuxMessagesLab"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentLanesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentActivity",
                "CmuxNextAgentLanes",
                "CmuxNextAgentPane",
                "CmuxNextApps",
                "CmuxNextBridge",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHome",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextTestSupport",
                "CmuxNextUpdater",
                "CmuxNextWakeups",
                .product(name: "CmuxAgentBrands", package: "CmuxAgentBrands"),
                .product(name: "MessagesLabSidebar", package: "CmuxMessagesLab"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextDaemonServiceTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextDaemon",
                "CmuxNextDaemonRecovery",
                "CmuxNextDaemonService",
                "CmuxNextLayout",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxUpdater", package: "CmuxUpdater"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextOnboardingTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentIntegrations",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextOnboarding",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAccountsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAccounts",
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextAppCore",
                "CmuxNextBrowser",
                "CmuxNextCloud",
                "CmuxNextCodeRouter",
                "CmuxNextDesign",
                "CmuxNextHomeEngine",
                "CmuxNextHomeModel",
                "CmuxNextOnboarding",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextTestSupport",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentCursorTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentCursor",
                .product(name: "CmuxAgentCursor", package: "CmuxAgentCursor"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAppCoreTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextAppCore",
                "CmuxNextBridge",
                "CmuxNextDaemon",
                "CmuxNextLayout",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBrowserTabsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBrowser",
                "CmuxNextBrowserTabs",
                "CmuxNextDaemon",
                "CmuxNextDesignTokens",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCookieImportTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserImport",
                "CmuxNextCookieImport",
                "CmuxNextDesign",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextCrashReportingTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextControl",
                "CmuxNextCrashReporting",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextDiffTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentGit",
                "CmuxNextBrowserCore",
                "CmuxNextDiff",
                "CmuxNextPages",
                "CmuxNextSettings",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextFilesUITests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextFiles",
                "CmuxNextFilesUI",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextFocusUITests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextFocus",
                "CmuxNextFocusUI",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHibernationTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextHibernation",
                "CmuxNextWakeups",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHistoryTests",
            dependencies: ["CmuxNextHistory"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextImportCardsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextBrowserImport",
                "CmuxNextCompat",
                "CmuxNextImportCards",
                "CmuxNextImportSuggestions",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextNotificationsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextNotifications",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextRemoteBrowserTests",
            dependencies: ["CmuxNextRemoteBrowser"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextRemoteLocalhostTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDaemon",
                "CmuxNextRemoteLocalhost",
                "CmuxNextRemoteLocalhostService",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextRemoteTests",
            dependencies: ["CmuxNextRemote"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextServerTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentActivity",
                "CmuxNextBrowserImport",
                "CmuxNextDesign",
                "CmuxNextPages",
                "CmuxNextProcessEnvironment",
                "CmuxNextRemote",
                "CmuxNextServer",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextSettingsWindowTests",
            dependencies: ["CmuxNextSettingsWindow"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextSidebarActionsTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextDesign",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextSidebarActions",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextWindowRulesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDaemon",
                "CmuxNextWindowRules",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBookmarksTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextBookmarks",
                "CmuxNextBrowser",
                "CmuxNextPageContract",
                "CmuxNextPages",
                "CmuxNextTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextChromeIntegrationTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextBridge",
                "CmuxNextBrowser",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextDesignTokens",
                "CmuxNextFavicons",
                "CmuxNextHome",
                "CmuxNextIcons",
                "CmuxNextLayout",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextResources",
                "CmuxNextSettings",
                "CmuxNextSettingsWindow",
                "CmuxNextSidebar",
                "CmuxNextTabs",
                "CmuxNextTestSupport",
                "CmuxNextUpdatedCard",
                "CmuxNextUpdater",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextComputerUsePreviewTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextComputerUsePreview",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings,
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .testTarget(
            name: "CmuxNextFeatureIntegrationTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextAppHealth",
                "CmuxNextAppTry",
                "CmuxNextControl",
                "CmuxNextDesign",
                "CmuxNextDevices",
                "CmuxNextMacScreen",
                "CmuxNextPages",
                "CmuxNextPalette",
                "CmuxNextServer",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextUpdater",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextPaneIntegrationTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextAgentPane",
                "CmuxNextBridge",
                "CmuxNextBrowser",
                "CmuxNextBrowserHistory",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextDesignTokens",
                "CmuxNextFocusUI",
                "CmuxNextHibernation",
                "CmuxNextHomeEngine",
                "CmuxNextLayout",
                "CmuxNextScreenshots",
                "CmuxNextServer",
                "CmuxNextSettings",
                "CmuxNextSignposts",
                "CmuxNextTerminal",
                "CmuxNextTerminalGeometry",
                "CmuxNextTestSupport",
                "CmuxNextWakeupsTestSupport",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings,
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .testTarget(
            name: "CmuxNextRepoGuardTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextTestExitTrace",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAgentActivityTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentActivity",
                "CmuxNextDesign",
                .product(name: "CmuxTheme", package: "CmuxTheme"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextBrowserImportTests",
            dependencies: ["CmuxNextBrowserImport"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextHomeEngineUITests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextActions",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextHome",
                "CmuxNextHomeEngine",
                "CmuxNextHomeModel",
                "CmuxNextHostedChief",
                "CmuxNextPageContract",
                "CmuxNextTestSupport",
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextTestSupportTests",
            dependencies: ["CmuxNextTestSupport"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextWakeupsTests",
            dependencies: ["CmuxNextWakeups"],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextWebUpdatesTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextDaemon",
                "CmuxNextPages",
                "CmuxNextUpdater",
                "CmuxNextWebUpdates",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextAppTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextActions",
                "CmuxNextAgentCursor",
                "CmuxNextAgentCursorVisibility",
                "CmuxNextAgentLanes",
                "CmuxNextAgentPane",
                "CmuxNextAgentPermissions",
                "CmuxNextAgentUpdates",
                "CmuxNextApp",
                "CmuxNextAppCore",
                "CmuxNextAppHealth",
                "CmuxNextAppTry",
                "CmuxNextApps",
                "CmuxNextBridge",
                "CmuxNextBrowserCore",
                "CmuxNextBrowserHistory",
                "CmuxNextBrowserHost",
                "CmuxNextBrowserImport",
                "CmuxNextBrowserTabs",
                "CmuxNextChecklist",
                "CmuxNextChromiumRuntime",
                "CmuxNextCloud",
                "CmuxNextCloudUI",
                "CmuxNextCompat",
                "CmuxNextComputerUse",
                "CmuxNextComputerUsePreview",
                "CmuxNextCookieImport",
                "CmuxNextCrashReporting",
                "CmuxNextDaemon",
                "CmuxNextDaemonRecovery",
                "CmuxNextDaemonService",
                "CmuxNextDesign",
                "CmuxNextDesignTestSupport",
                "CmuxNextDiff",
                "CmuxNextFavicons",
                "CmuxNextFeedClient",
                "CmuxNextFileGrid",
                "CmuxNextFiles",
                "CmuxNextFilesUI",
                "CmuxNextFloating",
                "CmuxNextFocus",
                "CmuxNextFocusUI",
                "CmuxNextHangReports",
                "CmuxNextHibernation",
                "CmuxNextHistory",
                "CmuxNextHistoryDaemon",
                "CmuxNextHistoryPages",
                "CmuxNextHome",
                "CmuxNextHomeEngine",
                "CmuxNextHomeModel",
                "CmuxNextHostPressureTunables",
                "CmuxNextHostedChief",
                "CmuxNextImportCards",
                "CmuxNextImportSuggestions",
                "CmuxNextKeepAwake",
                "CmuxNextLayout",
                "CmuxNextMacScreen",
                "CmuxNextMobile",
                "CmuxNextMobileHost",
                "CmuxNextNotifications",
                "CmuxNextNowPlaying",
                "CmuxNextOnboarding",
                "CmuxNextPages",
                "CmuxNextPagesTestSupport",
                "CmuxNextPalette",
                "CmuxNextRemote",
                "CmuxNextRemoteFetch",
                "CmuxNextRemoteLayerPane",
                "CmuxNextRemoteLocalhostService",
                "CmuxNextRemoteViewSessions",
                "CmuxNextScreenshots",
                "CmuxNextServer",
                "CmuxNextSessionTransfer",
                "CmuxNextSettings",
                "CmuxNextSidebar",
                "CmuxNextSidebarActions",
                "CmuxNextSignposts",
                "CmuxNextStash",
                "CmuxNextTabs",
                "CmuxNextTaskManagerPage",
                "CmuxNextTerminalGeometry",
                "CmuxNextTerminalSharing",
                "CmuxNextTestExitTrace",
                "CmuxNextTestSupport",
                "CmuxNextUpdatedCard",
                "CmuxNextUpdater",
                "CmuxNextVSCodeServer",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
                "CmuxNextWebUpdates",
                "CmuxNextWindowRules",
                "CmuxNextWorkspaceNaming",
                "CmuxNextWorkspaceRepair",
                // BuildSpaceFailClosedTests builds the misconfigured build space a dev build refuses with.
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxAgentQuestion", package: "CmuxAgentQuestion"),
                // GhosttyGlassMinimumContrastTests builds a Ghostty config.
                .product(name: "CmuxGhosttyKit", package: "CmuxGhosttyKit"),
                .product(name: "CmuxHomeCore", package: "CmuxHomeCore"),
                .product(name: "CmuxHomeRender", package: "CmuxHomeRender"),
                .product(name: "CmuxTheme", package: "CmuxTheme"),
                // UpdateLoadingIndicatorTests feeds Sparkle's update states.
                .product(name: "CmuxUpdater", package: "CmuxUpdater"),
                .product(name: "CmuxVNC", package: "CmuxVNC"),
                .product(name: "CmuxVisibleRows", package: "CmuxVisibleRows"),
                .product(name: "CmuxVisibleRowsTesting", package: "CmuxVisibleRows"),
                // ReduceMotionLoopTests builds the vendored Home typing indicators.
                .product(name: "MessagesLabHome", package: "CmuxMessagesLab"),
                .product(name: "MessagesLabSidebar", package: "CmuxMessagesLab"),
            ],
            swiftSettings: uiSwiftSettings,
            linkerSettings: [.linkedLibrary("c++")]
        ),
        // Phone model shared by the iPhone host (CmuxNextMobileHost): the cmux-mobile-host
        // supervisor, the paired-phone store, the daemon lane policy that cmux-mobile-host's
        // policy.rs mirrors, and the transport-free mobile.* compat adapter. No UI, no transport.
        .target(
            name: "CmuxNextMobile",
            // CCmuxAppFFI: the iPhone host's rules (cmux-mobile-host-core, the mobile_host op; MobileHostRules).
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CCmuxAppFFI",
                "CmuxNextCompat",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
                .product(name: "CmuxEgress", package: "CmuxEgress"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        // The cmux iPhone host (Settings > Mobile): follows the account and
        // mobile.allowIPhoneConnections, runs the bundled cmux-mobile-host through
        // CmuxNextMobile's MobileHostSupervisor, lists and removes the account's
        // phones, and projects the Settings page's card.
        .target(
            name: "CmuxNextMobileHost",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextBrowserCore",
                "CmuxNextCloud",
                "CmuxNextCompat",
                "CmuxNextDaemon",
                "CmuxNextDesign",
                "CmuxNextKeepAwake",
                "CmuxNextMobile",
                "CmuxNextSettings",
                "CmuxNextWakeups",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextMobileHostTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextAgentPane",
                "CmuxNextBrowser",
                "CmuxNextCompat",
                "CmuxNextDesign",
                "CmuxNextMobile",
                "CmuxNextMobileHost",
                "CmuxNextPages",
                "CmuxNextSettings",
                "CmuxNextTestSupport",
                "CmuxNextWakeups",
                "CmuxNextWakeupsTestSupport",
            ],
            swiftSettings: uiSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextMobileTests",
            dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py
                "CmuxNextCompat",
                "CmuxNextMobile",
                .product(name: "CMUXAuthCore", package: "CMUXAuthCore"),
            ],
            swiftSettings: daemonSwiftSettings
        ),
        .testTarget(
            name: "CmuxNextActionsTests",
            dependencies: ["CmuxNextActions"],
            swiftSettings: uiSwiftSettings
        ),
        .plugin(name: "DeviceGlyphGeneratorPlugin", capability: .buildTool(), path: "Plugins/DeviceGlyphGeneratorPlugin"),
    ] + [appFFI]

/// Targets in the Linux shape, each with every dependency it names also in it.
let linuxTargetNames: Set<String> = [
    "CmuxNextAgentPanePlacement",
    "CmuxNextAgentPanePlacementTests",
    "CmuxNextChromiumRuntime",
    "CmuxNextChromiumRuntimeTests",
    "CmuxNextCLIInstall",
    "CmuxNextCLIInstallTests",
    "CmuxNextCompat",
    "CmuxNextCompatTests",
    "CmuxNextCopyMode",
    "CmuxNextFocus",
    "CmuxNextFocusTests",
    "CmuxNextHostPressure",
    "CmuxNextHostPressureTests",
    "CmuxNextTerminalFind",
    "CmuxNextTerminalGeometry",
    "CmuxNextTerminalGeometryTests",
]

// CCmuxAppFFI on Linux: a system library over the crates' headers and libcmux_app_ffi.a built for the host, in place
// of the xcframework. `scripts/ci/app_ffi_linux.py build` writes LinuxAppFFI/module.modulemap (gitignored: the same
// module names as build-app-ffi.sh's headers_in, so imports do not change) and the library, whose directory swift build
// gets as -Xlinker -L DIR. Its own target name, so each name declares one target; appFFIDependency points the Linux
// shape's targets at it.
let linuxAppFFI: Target = .systemLibrary(name: "CCmuxAppFFILinux", path: "LinuxAppFFI")

let linuxTargets: [Target] = !targetsLinux ? [] : packageTargets.filter {
    linuxTargetNames.contains($0.name) && $0.name != appFFI.name
} + [linuxAppFFI]

let linuxPackageDependencies: [Package.Dependency] = [
    .package(path: "../../Shared/CmuxEgress"),
    .package(url: "https://github.com/apple/swift-atomics.git", from: "1.3.0"),
]

// The Apple shape comes first: scripts/cmux-next/arch_counts.py reads the first Package call.
let package = !targetsLinux ? Package(
    name: "CmuxNext",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
    ],
    products: packageProducts,
    dependencies: [
        .package(path: "../../Shared/CmuxEgress"),
        .package(path: "../../Shared/CmuxGhosttyKit"),
        .package(path: "../../Shared/CmuxLiveCode"),
        .package(path: "../../Shared/CMUXAuthCore"),
        .package(path: "../../Shared/CmuxAuthRuntime"),
        .package(path: "../../Shared/CmuxTheme"),
        // App Attest and DeviceCheck: the free tier's device proof (cx-ds09i).
        .package(path: "../../Shared/CmuxAppAttest"),
        .package(path: "../../Shared/CmuxAgentBrands"),
        // Vendored from manaflow-ai/cmux-cua at CMUX_CUA_PINNED_SHA (scripts/cmux_agent_cursor_vendor.py).
        .package(path: "../../Shared/CmuxAgentCursor"),
        .package(path: "../../Shared/CmuxAgentCursorKit"),
        .package(path: "../../Shared/CmuxHomeCore"),
        // The one Chief list rule, shared with the iPhone's Home.
        .package(path: "../../Shared/CmuxChiefList"),
        .package(path: "../../Shared/CmuxHomeRender"),
        // Agent questions: one harness-neutral model (plans/cmux-next/agent-questions.md).
        .package(path: "../../Shared/CmuxAgentQuestion"),
        // What the host may feed a chat page that does not drain (hung-page backpressure).
        .package(path: "../../Shared/CmuxPagePushBound"),
        // The Mac Home transcript: MessagesLabAppKitNative, vendored (home-mac.md).
        .package(path: "../../Shared/CmuxMessagesLab"),
        // RFB (VNC) client for compatibility hosts in the remote view pane (remote-desktop.md 12).
        .package(path: "../../Shared/CmuxVNC"),
        .package(path: "../../Shared/CmuxScreenKit"),
        // Any-content panes: the helper protocol (CmuxRemoteLayerWire) cmux and helpers share.
        .package(path: "../../Shared/CmuxRemoteLayerKit"),
        // The visible-rows contract: each list's work meter, and the test helper (Leo 2026-11-18, ask-1105ee4cc6).
        .package(path: "../../Shared/CmuxVisibleRows"),
        // Crash reports: the shared scrubber and the Sentry SDK at the same cap as the shared package.
        // The dynamic SDK (Sentry-Dynamic): see CmuxSentryTelemetry's Package.swift (personality routines).
        .package(path: "../../Shared/CmuxSentryTelemetry"),
        .package(url: "https://github.com/getsentry/sentry-cocoa.git", "9.3.0"..<"9.29.0"),
        // Sparkle driver shared with the legacy app (no bonsplit, no legacy deps).
        .package(path: "../CmuxUpdater"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.6"),
        // Lock-free atomics on macOS 14 for CmuxNextCompat.Atomic (already resolved through
        // other dependencies; Apache-2.0).
        .package(url: "https://github.com/apple/swift-atomics.git", from: "1.3.0"),
    ],
    targets: packageTargets,
) : Package(
    name: "CmuxNext",
    defaultLocalization: "en",
    dependencies: linuxPackageDependencies,
    targets: linuxTargets,
)
