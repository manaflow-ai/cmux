#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextAgentPane
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDiff
import CmuxNextGitHubViewer
import CmuxNextSettings
import CmuxNextControl
import os

private typealias JSON = CmuxNextSettings.JSONValue

/// `debug.new_tab {action: "bench_create", command}` (DEBUG builds): the instant-create budget of
/// Cmd-N, Cmd-T, Ctrl-` (New Terminal Tab), Cmd-D and Cmd-Shift-D, each driven through the real
/// key path (`debug.key`).
///
/// Per run it reports, in ms after the key:
/// - `key_ms`: the key's synchronous main-thread time (handler included);
/// - `visible_ms`: the first display frame at which the result shows (Cmd-N: the window shows
///   another workspace; Cmd-T, Ctrl-`: the focused pane shows another tab; Cmd-D / Cmd-Shift-D, New Column, New Row: the
///   window's focused pane is a new pane, a commit and not yet its pixels: `pane_ms` any of it on screen, `content_ms` its terminal's picture);
/// - `confirmed_ms`: the first frame at which the daemon's object replaced the provisional one
///   (no `pending_tab_` id, no provisional pane handle), or null within 5 s of the waits before it;
/// - `committed_ms`: a lower bound for key-to-pixels, null when the result first held in the visible tick's own pass (``BenchFrames/lastCommitted``);
/// - `key_changes`: the cmux windows' key-window gains and losses (`key.become`, `key.resign`) up to the daemon's confirm,
///   and `spans_full` true when the 512-span ring filled (the count may then be short);
/// - `frames_to_visible`: display frames from the key to `visible_ms` (1 = the next frame);
/// - `spans`: the main-thread spans and marks `BenchSpans` recorded (handler stages, daemon reply).
///
/// `new_browser` (PL-cef-tab, `scripts/cmux-next/cef-tab-bench.py`) is Cmd-Shift-L, or with `run` an action id (with `type`: keys typed at once after it, `omnibar` ``OmnibarFirstHolds``),
/// that action run as a person's (with `url`: a link opened in a new tab; `openBrowser.webkit`):
/// visible once the pane shows the new tab selected (its themed pane; `chrome_ms`: its browser view in it); `page_ms` the
/// first frame after its page painted (first contentful paint, or its load ended); the spans
/// include Chromium's main-thread steps (`CEFBenchMarks`: `cef.create_window`, `cef.tab_add`, ...).
/// `link_right` opens `url` (default example.com) from the focused pane as a link opened to the right (split right):
/// visible once the window shows another pane, `page_ms` once that pane's page painted. `dock_respawn` docks the focused pane's lone tab into a new left
/// dock and leaves a fresh terminal (a lone chat's new tab, ``ChatColumnPlacement``): visible once the window shows another pane.
/// `newtab_url` is Return on `url` typed into the focused pane's New Tab page (`replace`, as its `tab.open`; `beside`: Option-Return): visible once that pane shows a browser or a pane opens.
@MainActor
enum DebugInstantCreateBench {
    private static let frames = BenchFrames()

    enum Command: String, CaseIterable {
        case newWorkspace = "new_workspace", newTab = "new_tab", newTerminal = "new_terminal", splitRight = "split_right", splitDown = "split_down", newBrowser = "new_browser", linkRight = "link_right", githubRight = "github_right", diffRight = "diff_right", splitBrowser = "split_browser", dockRespawn = "dock_respawn", headerTerminal = "header_terminal", newTabURL = "newtab_url", newColumn = "new_column", newRow = "new_row"

        var key: (String, [String]) {
            switch self {
            case .newWorkspace: ("n", ["command"])
            case .newTab: ("t", ["command"])
            case .newTerminal: ("`", ["control"])
            case .splitRight: ("d", ["command"])
            case .splitDown, .newColumn, .newRow: self == .splitDown ? ("d", ["command", "shift"]) : ("x", self == .newRow ? ["control", "shift", "command"] : ["control", "command"])
            case .newBrowser, .linkRight, .githubRight, .diffRight, .splitBrowser, .dockRespawn, .headerTerminal, .newTabURL: ("l", ["command", "shift"])
            }
        }
    }

    static func run(_ params: [String: CmuxNextSettings.JSONValue], _ controller: WindowController, _ services: AppServices) async -> CmuxNextSettings.JSONValue {
        guard let command = params["command"]?.stringValue.flatMap(Command.init(rawValue:)) else {
            return .object(["error": .string("command: one of \(Command.allCases.map(\.rawValue).joined(separator: ", "))")])
        }
        // `header_terminal`: the focused pane's agent chat, shown and wired (opened as a tab of the pane when it shows none), before the timed press of its header's Terminal.
        @MainActor func chat() -> AgentPaneView? { controller.content?.focusedPane?.currentTabKey.flatMap { services.agentTabs.existingView($0) }.flatMap { $0.isShownReady && $0.model.header != nil ? $0 : nil } }
        if command == .headerTerminal, chat() == nil, let pane = controller.content?.focusedPane { services.agentTabs.openTab(in: pane); frames.start(); _ = await frames.settled(until: { chat() != nil }, start: .now, window: 0, deadline: 15_000); _ = frames.stop() }
        let before = Probe(controller), webKitSpare = (state: services.cache.webKit.spareTab.state, taken: services.cache.webKit.spareTab.taken) // a new WebKit tab takes the spare made ahead, or builds its view on the key's turn
        let shownBrowsers = Probe.browserTabs(controller) // a page painted before the press is never the new one
        let (key, modifiers) = command.key
        frames.start(); BenchSpans.begin()
        services.cache.cef.benchMarks.arm { name, milliseconds in BenchSpans.mark(name, milliseconds: milliseconds) }
        defer { services.cache.cef.benchMarks.arm(nil) }
        // The GitHub page's `shown` marks (`content` when it drew its pull request) and the open's answer, reported as `github`.
        let githubShown = OSAllocatedUnfairLock(initialState: [String]()), githubURL = params["url"]?.stringValue
        let githubTab = command == .githubRight ? WebPageTab.registerGitHub(services) : nil
        githubTab?.onShown = { url, content in githubShown.withLock { $0.append(url == githubURL ? (content ? "content" : "empty") : "other") } }
        defer { githubTab?.onShown = nil }
        // The diff tab's `cmux.diff.shown` (its first hunk on screen, with the page's timeline) and the host's steps.
        let diffShown = OSAllocatedUnfairLock<JSON?>(initialState: nil), timeline = command == .diffRight ? services.viewers.diffPages.timeline : nil
        timeline?.onShown = { params in diffShown.withLock { $0 = params } }
        timeline?.onMark = { BenchSpans.mark($0) }
        defer { timeline?.onShown = nil; timeline?.onMark = nil }
        let start = ContinuousClock.now
        if command == .linkRight, let url = URL(string: params["url"]?.stringValue ?? "https://example.com/") {
            let placement = services.linkOpener.placement
            services.linkOpener.placement = { .splitRight }
            services.linkOpener.openWeb(url, from: controller.content?.focusedPane, background: false)
            services.linkOpener.placement = placement
        } else if command == .githubRight, let url = URL(string: params["url"]?.stringValue ?? ""), let pane = controller.content?.focusedPane {
            // As a chat's link card left it: the pull request already in the app's cache, so the page draws it at once.
            if params["seed"]?.boolValue == true, let fixture = AgentPanePullRequest(ghView: Data(GitHubPageProvider.benchFixture(url).utf8)) {
                AgentReplyPullRequests.shared.seed(fixture, for: url)
            }
            let placement = services.linkOpener.placement
            services.linkOpener.placement = { .splitRight }
            githubShown.withLock { [opened = WebPageTab.openGitHub(url, from: pane, services: services, explicit: true)] in $0.append("opened:\(opened.map(String.init) ?? "nil")") }
            services.linkOpener.placement = placement
        } else if command == .diffRight, let folder = params["folder"]?.stringValue, let pane = controller.content?.focusedPane {
            // task-owner: one bench open of the folder's diff tab in the pane (as `openDiffViewer`); ends when it opens or is refused
            Task { [diffPages = services.viewers.diffPages] in _ = try? await diffPages.open(folder: URL(fileURLWithPath: folder, isDirectory: true), in: pane, focus: true) }
        } else if command == .newTabURL { // no New Tab page focused: nothing opens, the run misses
            if let pane = controller.content?.focusedPane, let key = pane.currentTabKey, services.agentTabs.isNewTabPage(key) { NewTabPage.replace(key, with: AgentPaneOpenTab(kind: .browser, text: params["url"]?.stringValue ?? "https://example.com/", beside: params["beside"]?.boolValue == true), cwd: nil, in: pane) }
        } else if command == .dockRespawn, let pane = controller.content?.focusedPane, let tab = pane.pane.tabs.first {
            TabMoves.toNewDockColumn(tab, anchor: pane.pane, edge: .left, role: .agentChat, respawn: .terminal(SpawnOptions()), services: services)
        } else if command == .headerTerminal { chat()?.model.header?.run("splitRight", nil)
        } else if let action = params["run"]?.stringValue ?? (command == .splitBrowser ? "splitBrowserRight" : nil) {
            let arguments = params["url"]?.stringValue.map { ["url": ActionValue.string($0)] } ?? [:]
            _ = services.registry.perform(ActionID(rawValue: action), invocation: ActionInvocation(arguments: arguments))
        } else { _ = DebugKey.send(["key": .string(key), "modifiers": .array(modifiers.map(JSON.string)), "window": .string(controller.state.id)], services: services) }
        let keyMilliseconds = BenchSpans.ms(.now - start)
        let typed = command == .newBrowser && params["url"] == nil ? params["type"]?.stringValue : nil, omnibar = OmnibarFirstHolds(typed: typed); for character in typed ?? "" { _ = DebugKey.send(["key": .string(String(character)), "window": .string(controller.state.id)], services: services) } // `type` (a blank new_browser): keys typed at once after it, read on every wait's ticks (OmnibarFirstHolds)
        @MainActor func noteOmnibar() { let probe = Probe(controller), bar = probe.tab != before.tab ? probe.browser?.chrome?.addressBar : nil; omnibar.note(editing: bar?.editsAsFirstResponder, text: bar?.displayedText, at: BenchSpans.ms(.now - start)) }
        let visible = await frames.settled(until: { noteOmnibar(); return before.changed(command, Probe(controller)) }, start: start, window: 0, deadline: 5_000, watchCommits: true)
        let committed = frames.lastCommitted
        let chrome = visible == nil || (command != .newBrowser && !(command == .newWorkspace && params["run"] != nil)) ? nil : await frames.settled(until: { noteOmnibar(); return Probe(controller).browser != nil }, start: start, window: 0, deadline: 5_000)
        // A link or browser opened to the right: its new pane's page (any shown pane of the window), first paint or load end.
        let opensRight = command == .linkRight || command == .splitBrowser || command == .newTabURL
        // The GitHub page: the frame after it drew the pull request (its `shown` mark, not its loading state), with or without `visible`.
        // The diff tab: the frame after its page reported the first hunk drawn (`cmux.diff.shown`).
        let github = command == .githubRight ? params["url"]?.stringValue : nil, diff = command == .diffRight
        if visible != nil, typed != nil { _ = await frames.settled(until: { noteOmnibar(); return omnibar.done }, start: start, window: 0, deadline: 5_000) }
        let page = (visible == nil && github == nil && !diff) || (command != .newBrowser && !opensRight && github == nil && !diff) ? nil
            : await frames.settled(until: {
                if diff { return diffShown.withLock { $0 != nil } }
                if github != nil { return githubShown.withLock { $0.contains("content") } }
                return opensRight ? Probe.anyPagePainted(controller, services, besides: shownBrowsers) : Probe(controller).pagePainted(services)
            }, start: start, window: 0, deadline: BenchSpans.ms(.now - start) + (diff ? 20_000 : 5_000)) // its own window: a typed wait that ran to its deadline (keys lost) left later waits none, and they read as never
        let opensNewTab = visible != nil && (command == .newWorkspace || command == .newTab), shownAt = OSAllocatedUnfairLock<Double?>(initialState: nil) // Cmd-N, Cmd-T: `shown_ms`, the first frame showing the page's empty state (its pixels or its picture) with nothing kept over it; `ready_ms` also counts a page held away or under the ground
        let ready = !opensNewTab ? nil : await frames.settled(until: { if shownAt.withLock({ $0 == nil }), Probe.newTabShown(controller) { shownAt.withLock { $0 = BenchSpans.ms(.now - start) } }; return Probe(controller).newTabReady(services) }, start: start, window: 0, deadline: 5_000)
        var shown = opensNewTab ? shownAt.withLock({ $0 }) : nil; if opensNewTab, shown == nil { shown = await frames.settled(until: { Probe.newTabShown(controller) }, start: start, window: 0, deadline: 5_000) }
        let paneShows = [Command.splitRight, .splitDown, .newColumn, .newRow].contains(command) && visible != nil, firsts = OSAllocatedUnfairLock(initialState: [Double?](repeating: nil, count: 3)); @MainActor func notePanes(at: Double, tick: Bool = true) -> Bool { let now = [tick && paneShows && Probe.newPaneShows(controller, content: false), tick && paneShows && Probe.newPaneShows(controller, content: true), Probe(controller).confirmed(command)]; return firsts.withLock { first in for index in now.indices where now[index] && first[index] == nil { first[index] = at }; return first[2] != nil && (!paneShows || (first[0] != nil && first[1] != nil)) } }; if let visible, !notePanes(at: visible, tick: false) { _ = await frames.settled(until: { notePanes(at: BenchSpans.ms(.now - start)) }, start: start, window: 0, deadline: BenchSpans.ms(.now - start) + 5_000) }; let (paneOnScreen, paneContent, confirmed) = firsts.withLock { ($0[0], $0[1], $0[2]) } // one wait records the first frame tick of each mark (only `confirmed`, which no time changes, takes `visible`'s tick when it holds then; the pixels are read in a tick): `pane_ms` (the new pane's pixels on screen; a column the camera reveals is past the edge at `visible_ms`), `content_ms`, `confirmed`. Waits one after the other read each mark at the first tick after the mark before.
        let spans = BenchSpans.end(), stats = frames.stop()
        let refresh = { if case .object(let fields) = stats, let value = fields["refresh_ms"]?.doubleValue, value > 0 { return value }; return 1_000.0 / 60 }()
        return .object([
            "command": .string(command.rawValue), "key_ms": .number(keyMilliseconds),
            "visible_ms": visible.map { .number($0) } ?? .null, "confirmed_ms": confirmed.map { .number($0) } ?? .null,
            "committed_ms": committed.map { .number($0) } ?? .null, "key_changes": .number(Double(spans.count(where: { $0.name.hasPrefix("key.") }))), "spans_full": .bool(spans.count >= BenchSpans.capacity),
            "page_ms": page.map { .number($0) } ?? .null, "ready_ms": ready.map { .number($0) } ?? .null, "shown_ms": shown.map { .number($0) } ?? .null, "chrome_ms": chrome.map { .number($0) } ?? .null, "pane_ms": paneOnScreen.map { .number($0) } ?? .null, "content_ms": paneContent.map { .number($0) } ?? .null, "omnibar": omnibar.report(editing: Probe(controller).browser?.chrome?.addressBar.editsAsFirstResponder, text: Probe(controller).browser?.chrome?.addressBar.displayedText), "github": .array(githubShown.withLock { $0 }.map(JSON.string)), "diff": diffShown.withLock { $0 } ?? .null,
            "engine": .string(Probe(controller).browser.map { $0.tab.engineKind == .cef ? "cef" : "webkit" } ?? "none"), "spare_window": .string(services.cache.cef.spareWindowState), "webkit_spare": .string(webKitSpare.state), "webkit_spare_taken": .bool(services.cache.webKit.spareTab.taken > webKitSpare.taken),
            "frames_to_visible": visible.map { .number(($0 / refresh).rounded(.up)) } ?? .null, "main_thread_spans_ms": .number(BenchSpanSum(spans.map { (name: $0.name, milliseconds: $0.milliseconds) }).mainThread),
            "spans": .array(spans.map { .object(["name": .string($0.name), "at": .number($0.start), "ms": .number($0.milliseconds)]) }),
            "frames": stats,
        ])
    }

    /// What the window shows, read each frame.
    private struct Probe {
        var workspace: String?, pane: ObjectIdentifier?, paneHandle: UInt64?, paneCount: Int
        var tab: String?
        /// The focused pane's browser, when its view is in the pane and the tab is selected in the strip.
        var browser: BrowserEntry?
        var selected: String? // the focused pane's selected tab in its strip

        init(_ controller: WindowController) {
            let content = controller.content, focused = content?.focusedPane
            (workspace, paneCount) = (content?.workspace.id, content?.panes.count ?? 0)
            (pane, paneHandle) = (focused.map(ObjectIdentifier.init), focused?.pane.handle.rawValue)
            (tab, selected) = (focused?.currentTabKey, focused?.stripModel.selectedID?.rawValue)
            if let focused, focused.view.hostsContent, focused.stripModel.selectedID?.rawValue == tab,
               case .browser(let entry) = focused.currentContent { browser = entry }
        }

        /// The browser tabs the window's panes show.
        static func browserTabs(_ controller: WindowController) -> Set<String> {
            Set(controller.content?.panes.values.compactMap { if case .browser(let entry) = $0.currentContent { entry.tab.id.rawValue } else { nil } } ?? [])
        }

        /// Whether a pane of the window shows a browser, other than `besides`, whose page painted (``pagePainted(_:)``).
        static func anyPagePainted(_ controller: WindowController, _ services: AppServices, besides: Set<String>) -> Bool {
            controller.content?.panes.values.contains { pane in
                guard pane.view.hostsContent, case .browser(let entry) = pane.currentContent,
                      !besides.contains(entry.tab.id.rawValue) else { return false }
                if case .finished = entry.tab.state.phase { return true }
                return services.cache.cef.benchMarks.firstPaints[entry.tab.id.rawValue] != nil
            } ?? false
        }

        /// The shown browser's page painted content (Chromium's first contentful paint) or loaded.
        func pagePainted(_ services: AppServices) -> Bool {
            guard let browser else { return false }
            if case .finished = browser.tab.state.phase { return true }
            return services.cache.cef.benchMarks.firstPaints[browser.tab.id.rawValue] != nil
        }
        @MainActor static func newTabShown(_ c: WindowController) -> Bool { guard c.root.paintHold.kept == nil, let pane = c.content?.focusedPane, pane.view.paintHold.kept == nil, pane.view.window != nil, !pane.view.isHiddenOrHasHiddenAncestor, case .agent(let view) = pane.currentContent else { return false }; return view.debugPageOnScreen || pane.view.launchImageView != nil } // the focused pane shows its page's own pixels (``AgentPaneView/debugPageOnScreen``) or its picture; neither the window nor the pane keeps what showed before
        @MainActor static func newPaneShows(_ c: WindowController, content: Bool) -> Bool { guard let pane = c.content?.focusedPane, let layout = c.content?.layoutView, pane.presence == .visible, !pane.view.isHiddenOrHasHiddenAncestor, layout.shownWidth(of: pane.layoutPaneID) >= 1 else { return false }; guard content else { return true }; if case .terminal(let entry) = pane.currentContent { return pane.view.hostsContent && entry.session.showsContent }; return false } // the focused (new) pane's pixels on screen: its host shown, at least 1 pt of its last frame inside the screen (`LayoutRootView.shownWidth`); with `content`, showing its terminal's own picture
        @MainActor func newTabReady(_ services: AppServices) -> Bool { tab.map { selected == $0 && (LocalPageTab.page(of: $0) == .nativeNewTab || services.agentTabs.existingView($0)?.isShownReady == true) } ?? false }

        func changed(_ command: Command, _ now: Probe) -> Bool {
            switch command {
            case .newWorkspace: now.workspace != nil && now.workspace != workspace
            case .newTab, .newTerminal, .diffRight: now.pane == pane && now.tab != nil && now.tab != tab
            case .newBrowser: now.pane == pane && now.tab != nil && now.tab != tab && now.tab == now.selected
            case .splitRight, .splitDown, .newColumn, .newRow: now.workspace == workspace && now.pane != pane && now.paneCount > paneCount
            case .linkRight, .githubRight, .splitBrowser, .dockRespawn, .headerTerminal: now.workspace == workspace && now.paneCount > paneCount
            case .newTabURL: now.workspace == workspace && (now.paneCount > paneCount || (now.pane == pane && now.browser != nil && now.tab != tab))
            }
        }

        func confirmed(_ command: Command) -> Bool {
            let realTab = tab.map { !$0.hasPrefix(ProvisionalTab.idPrefix) } ?? false
            switch command {
            case .newWorkspace, .newTab, .newTerminal, .newBrowser, .diffRight, .newTabURL: return realTab
            case .splitRight, .splitDown, .newColumn, .newRow, .linkRight, .githubRight, .splitBrowser, .dockRespawn, .headerTerminal: return realTab && (paneHandle ?? .max) < (1 << 62)
            }
        }
    }
}
#endif
