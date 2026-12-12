import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A close's swap onto a workspace that has drawn nothing keeps the closed workspace on screen under the loading cover
/// (``WorkspaceCloseCoversAtTheSwapTests``), but the closed workspace did not keep its look: at the daemon's answer, a
/// few frames on, the gone-tab watchers (`GoneTabWatch`, the agent tabs' `releaseGoneTabs`) let go of its tabs'
/// terminal surfaces and chat pages, and the cover lay over an empty white pane (about 48 refreshes on a built app at
/// first launch). A chat draws in a window of its own (a Chromium page's child window), so no copy of the workspace's
/// layers could stand in for it.
///
/// The closed workspace's tabs stay listed for those watchers while the window keeps it, so its terminals and chats stay
/// and keep drawing under the cover; the watchers let them go when the hold ends, however it ends.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceCloseKeepsItsContentTests {
    typealias Blank = WorkspaceSwitchNoBlankFrameTests
    typealias Waits = WorkspaceSwitchWaitsForFirstDrawTests
    typealias Close = WorkspaceCloseWaitsForFirstDrawTests

    /// Workspaces a, b and c, one terminal tab each.
    static func tree(listing names: [String] = ["a", "b", "c"]) -> DaemonTree {
        let all = ["a", "b", "c"].enumerated().filter { names.contains($0.element) }.map { index, name in
            let pane = PaneSnapshot(id: DaemonPaneID(rawValue: UInt64(index + 1)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), title: "~")])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "close-keeps-\(name)"), name: name,
                                     screens: [ScreenSnapshot(id: DaemonScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])])
        }
        var tree = DaemonTree(registryID: "s-local", workspaces: all)
        tree.personal = PersonalState(workspaces: names.enumerated().map { PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "close-keeps-\($1)"), index: $0) })
        return tree
    }

    struct Fixture {
        let services: AppServices
        let controller: WindowController
        let window: NSWindow
        let store: DaemonStore
        let a: WorkspaceModel, b: WorkspaceModel, c: WorkspaceModel
        /// a's content, shown; b's and c's pages, which have not painted and have no picture (chats not shown since launch).
        let shown: WorkspaceContentController
        let bPage: Blank.UnpaintedPage, cPage: Blank.UnpaintedPage
        /// a's one tab, and the tabs a gone-tab watcher let go of (as the app's watchers let go of a terminal or a chat).
        let tab: String
        let watch = GoneTabWatch()
        let released = Released()

        var root: WindowRootView { controller.root }

        func close() {
            controller.teardown()
            window.close()
        }
    }

    final class Released { var tabs: [String] = [] }

    /// One window listing a, b and c, showing a; b and c showed before, so each holds an unpainted page. The window's hold
    /// waits for a page up to ``Waits/bound`` on `clock`.
    static func open(_ clock: ManualClock) async throws -> Fixture {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), keyWindowSource: { nil }, appActiveSource: { true },
                                   heldKeyReplay: { event, _, _ in NSApp?.sendEvent(event) }, memoryPressureSource: ManualMemoryPressureSource())
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let a = try #require(store.workspaces.first { $0.name == "a" })
        let b = try #require(store.workspaces.first { $0.name == "b" })
        let c = try #require(store.workspaces.first { $0.name == "c" })
        let controller = try #require(services.windows.openWindow(workspaces: [a.id, b.id, c.id], frame: CGRect(x: 200, y: 200, width: 1200, height: 760)))
        let window = try #require(controller.window)
        let root = controller.root
        var pages: [Blank.UnpaintedPage] = []
        for workspace in [b, c] {
            controller.showWorkspace(requested: workspace.id)
            try await PinnedPageTests.until({ controller.content?.workspace === workspace && root.paintHold.kept == nil }, report: { "workspace \(workspace.name) never showed" })
            let page = Blank.UnpaintedPage(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            page.hasPicture = false
            pages.append(page)
            let content = try #require(controller.content)
            content.contentView.addSubview(page)
        }
        controller.showWorkspace(requested: a.id)
        try await PinnedPageTests.until({ controller.content?.workspace === a && root.paintHold.kept == nil }, report: { "workspace a never showed" })
        root.paintHold.clock = clock
        root.paintHold.displayFramesPerSecond = { _ in 60 }
        root.paintHold.firstDrawLimit = Waits.bound
        let shown = try #require(controller.content)
        let tab = try #require(a.screens.first?.panes.first?.tabs.first?.id)
        let fixture = Fixture(services: services, controller: controller, window: window, store: store, a: a, b: b, c: c,
                              shown: shown, bPage: pages[0], cPage: pages[1], tab: tab)
        fixture.watch.track(fixture.tab, in: store) { [released = fixture.released] in released.tabs.append($0) }
        return fixture
    }

    /// Cmd-W on a onto b, then the daemon's answer (its tree no longer lists a). The window keeps a under the cover.
    static func closeA(_ fixture: Fixture) throws {
        let answered = Close.press(closing: fixture.a.id)
        fixture.controller.showWorkspace(requested: fixture.b.id)
        try #require(fixture.root.paintHold.kept === fixture.shown.contentView, "the window did not keep a while b's page paints")
        fixture.store.apply(snapshot: Self.tree(listing: ["b", "c"]))
        answered()
    }

    /// Lets the watcher's stream run (it wakes on the main actor after a tab-list change).
    static func turns() async { for _ in 0..<200 { await Task.yield() } }

    enum Ending: String, CaseIterable, CustomTestStringConvertible {
        case draw, limit, secondClose, switchAway
        var testDescription: String { rawValue }
    }

    /// The count: a's tab (its terminal or chat) stays while the window keeps a under the cover after the daemon's
    /// answer, and the watcher lets it go once the hold ends: at b's draw, at the hold's limit, or at the draw of the
    /// workspace a second close or a switch away went on to (the hold hands on and keeps a until then). Nothing of a
    /// stays once the window no longer shows it.
    @Test(arguments: Ending.allCases) func aClosedWorkspacesTabsStayUntilTheHoldEnds(ending: Ending) async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        try Self.closeA(fixture)
        await Self.turns()
        let goneTurns = fixture.store.liveTreeLists(tab: fixture.tab) == true && fixture.released.tabs.isEmpty ? 0 : 1
        #expect(goneTurns == 0, "\(goneTurns) turns the closed workspace's tab was let go while the window still showed it: its terminal or chat left, a blank under the cover")
        switch ending {
        case .draw:
            fixture.bPage.paint()
        case .limit:
            try await Waits.passUsualLimit(clock)
            try await clock.waitForSleeper()
            #expect(fixture.released.tabs.isEmpty && Waits.cover(in: fixture.root) != nil, "the closed workspace's tab went before the hold's limit")
            clock.advance(by: Waits.bound)
        case .secondClose, .switchAway:
            let answered = ending == .secondClose ? Close.press(closing: fixture.b.id) : {}
            fixture.controller.showWorkspace(requested: fixture.c.id)
            answered()
            await Self.turns()
            #expect(fixture.root.paintHold.kept === fixture.shown.contentView && fixture.released.tabs.isEmpty, "the hand-off let a go before the next workspace drew")
            fixture.cPage.paint()
        }
        try await PinnedPageTests.until({ fixture.root.paintHold.kept == nil }, report: { "the hold never ended (\(ending.rawValue))" })
        try await PinnedPageTests.until({ fixture.released.tabs == [fixture.tab] }, report: { "the closed workspace's tab outlived the hold (\(ending.rawValue)): released \(fixture.released.tabs)" })
        #expect(fixture.store.liveTreeLists(tab: fixture.tab) == false && fixture.store.heldTabIDs.isEmpty, "a held tab stayed listed after the hold (\(ending.rawValue))")
    }

    /// Could break (a): the window closes while it keeps a under the cover. Its teardown cancels the hold; a's tab is
    /// released then, not left held (listed for the watchers) for the store's life.
    @Test func aWindowClosedDuringTheHoldReleasesItsTabs() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        let closing = Result { try Self.closeA(fixture) }
        await Self.turns()
        let heldDuring = fixture.store.liveTreeLists(tab: fixture.tab) == true
        fixture.close()
        try closing.get()
        await Self.turns()
        #expect(heldDuring, "the closed workspace's tab was let go while the window still showed it")
        #expect(!fixture.store.heldTabIDs.contains(fixture.tab) && fixture.store.liveTreeLists(tab: fixture.tab) == false,
                "a window closed during the hold left the closed workspace's tab held: \(fixture.store.heldTabIDs)")
        try await PinnedPageTests.until({ fixture.released.tabs == [fixture.tab] }, report: { "the watcher never let the closed workspace's tab go: \(fixture.released.tabs)" })
    }

    /// Could break (the closed chat): a chat on Chromium draws in a page window of its own over its pane, above the cover.
    /// While the hold keeps a, that window lets the pointer through to the cover (no click reaches the chat just closed);
    /// it takes the pointer again when the hold ends. A window that already let it through stays as it was.
    @Test func aClosedChatsPageWindowTakesNoClickDuringTheHold() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        try Self.closeA(fixture)
        let page = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
        let through = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
        for window in [page, through] { window.isReleasedWhenClosed = false } // closed below, released by ARC alone
        through.ignoresMouseEvents = true
        PaintHoldKeptPages.still([page, through], of: fixture.shown.contentView, until: fixture.root.paintHold)
        #expect(page.ignoresMouseEvents, "the closed chat's page window takes clicks over the cover")
        fixture.bPage.paint()
        try await PinnedPageTests.until({ fixture.root.paintHold.kept == nil }, report: { "b's page painted and the window still kept a" })
        #expect(!page.ignoresMouseEvents && through.ignoresMouseEvents, "the hold's end did not give the page windows back as they were")
        page.close(); through.close()
    }

    /// At the hold's end the gone-tab watchers let a's tabs go while a is still in the window, before its teardown takes
    /// it out. A chat page let go then is parked in the window with its drawn frame and kept for Reopen Closed. Let go
    /// after the teardown (the watchers woke a turn later), it had left the window: an Undo brought it back with no frame
    /// drawn though it counted as painted, so the window's hold ended at once and the reopened chat showed an empty body
    /// for a few refreshes.
    @Test func theHoldsEndLetsTheTabsGoBeforeTheTeardown() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        let seen = Released(), watch = GoneTabWatch()
        watch.track(fixture.tab, in: fixture.store) { [seen, content = fixture.shown.contentView] _ in seen.tabs.append(content.window != nil ? "in" : "out") }
        try Self.closeA(fixture)
        await Self.turns()
        fixture.bPage.paint()
        try await PinnedPageTests.until({ !seen.tabs.isEmpty }, report: { "the watcher never let the closed workspace's tab go" })
        #expect(seen.tabs == ["in"], "the closed workspace's tab was let go after its teardown took it out of the window: \(seen.tabs)")
    }

    /// Could break: Undo of the close during the hold brings a back (the daemon lists it again): its tab is listed once,
    /// and the hold's end lets nothing go and holds nothing.
    @Test func undoDuringTheHoldKeepsTheTabOnce() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        try Self.closeA(fixture)
        fixture.store.apply(snapshot: Self.tree())
        await Self.turns()
        fixture.bPage.paint()
        try await PinnedPageTests.until({ fixture.root.paintHold.kept == nil }, report: { "b's page painted and the window still kept a" })
        await Self.turns()
        let listed = fixture.store.workspaces.filter { $0.name == "a" }.flatMap { $0.screens.flatMap(\.panes).flatMap(\.tabs) }.filter { $0.id == fixture.tab }
        #expect(listed.count == 1 && fixture.released.tabs.isEmpty && fixture.store.heldTabIDs.isEmpty,
                "the undone close's tab: listed \(listed.count) times, released \(fixture.released.tabs), held \(fixture.store.heldTabIDs)")
    }

    /// A view in the closed workspace that takes the keyboard, as its terminal does, and counts the keys it hears.
    final class KeyTaker: NSView {
        var keys = 0
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) { keys += 1 }
    }

    /// Could break (c): a's terminal had the keyboard when Cmd-W closed a. While the window keeps a under the cover, a key
    /// typed goes to b, never to the held closed terminal (its view still lives and still takes keys).
    @Test func keysDuringTheHoldNeverReachTheHeldTerminal() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        fixture.controller.focus.send(.windowKey(true))
        let terminal = KeyTaker(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        fixture.shown.contentView.addSubview(terminal)
        try #require(fixture.window.makeFirstResponder(terminal), "setup: a's terminal did not take the keyboard")
        try Self.closeA(fixture)
        await Self.turns()
        let aPane = try #require(fixture.a.screens.first?.panes.first?.id)
        #expect(fixture.controller.focus.state.pane != aPane, "the focus stayed on the closed workspace's pane")
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: fixture.window.windowNumber, context: nil, characters: "x",
                                                charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        fixture.window.sendEvent(key)
        let responder = fixture.window.firstResponder as? NSView
        #expect(terminal.keys == 0 && responder?.isDescendant(of: fixture.shown.contentView) != true,
                "a key typed during the hold reached the closed workspace (\(terminal.keys) keys, responder \(String(describing: responder)))")
        #expect(fixture.root.paintHold.kept === fixture.shown.contentView, "the hold ended early")
    }

    /// Could break (d): during the hold a's tab shows nowhere as open: not in the store, not in the sidebar, not in the
    /// strip of any pane of the workspace on screen. Only the closed workspace itself, under the cover, still draws it.
    @Test func theHeldTabsListNowhere() async throws {
        let clock = ManualClock()
        let fixture = try await Self.open(clock)
        defer { fixture.close() }
        try Self.closeA(fixture)
        await Self.turns()
        try await PinnedPageTests.until({ !fixture.controller.sidebar.model.lists(SidebarWorkspaceID(fixture.a.id)) }, report: { "the sidebar still lists the closed workspace" })
        #expect(fixture.store.tab(id: fixture.tab) == nil && !fixture.store.workspaces.contains { $0.id == fixture.a.id },
                "the store still shows the closed workspace's tab as open")
        let content = try #require(fixture.controller.content)
        #expect(content !== fixture.shown && !content.panes.values.contains { $0.stripModel.tabs.contains { $0.id.rawValue == fixture.tab } },
                "a strip on screen lists the closed workspace's tab")
        #expect(fixture.root.paintHold.kept === fixture.shown.contentView, "the hold ended early")
    }
}
