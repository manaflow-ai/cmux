import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextHibernation
@testable import CmuxNextLayout
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// WHAT A WORKSPACE SWITCH LEAVES BEHIND IS THE SAME IN A LARGE SESSION AS IN A SMALL ONE (the session-sized parts of
/// ``WorkspaceSwitchWorkTests``). A switch between two warm workspaces (``ActionWakesSession``, 200 and 1,200 other
/// workspaces) runs through the sidebar's real entry point with browser hibernation on and 50 hidden pages in other
/// workspaces. For each switch away and back this suite counts:
///
/// - the hibernation replans and the hidden pages they read: one replan per switch (each pane of both workspaces
///   reported its tabs and each hidden page its hide, and each report replanned), the same pages in both sessions, and
///   a full rebuild after the switches changes no exemption, neighbor or freeze;
/// - the window records built whole: none for a switch (it changes the record's shown workspace only), and the record
///   saved after it is the record a full build gives (equal values, equal encoded bytes), also after a change of each
///   input a switch does not change (the sidebar width, the window frame, a dock, a remembered tab);
/// - the observation trackings one change wakes after 1 switch away and back and after 20: equal for the attention rings
///   and the window title (a parked workspace keeps its attention tracking; before, each switch back armed one more).
///
/// And for a chat page parked in a pane while the pane springs to a new width: no resize in a frame of the motion, one
/// size when it lands, and a show at the size it shows at (`PaneContentView.layoutParked`). The same for a divider or
/// column-edge drag that a person ends with a still pointer: its release springs nothing, and the drag's end sizes it.
@MainActor @Suite(.serialized)
struct WorkspaceSwitchSessionTests {
    nonisolated static let small = 200
    nonisolated static let large = 1_200
    static let hiddenPages = 50

    @MainActor final class Presenter: SurfacePresenter {
        func surfaceWasDisplaced(_ key: String) {}
        func surfaceIsFree(_ key: String) {}
    }

    struct Round: Equatable, CustomStringConvertible {
        /// Per switch (away, back): replans, hidden pages read, window records built whole.
        var replans: [Int] = []
        var visits: [Int] = []
        var recordBuilds: [Int] = []
        var planKept = false
        var recordKept = false
        /// Wakes of one change after 1 switch away and back, then after 20.
        var attentionWakes: [Int] = []
        var titleWakes: [Int] = []
        /// For a change of the sidebar width, the window frame, one dock, a remembered tab: the record saved changed and is
        /// the record a full build gives.
        var inputsKept: [Bool] = []

        var description: String {
            "replans \(replans), pages read \(visits), records built \(recordBuilds), plan kept \(planKept), record kept \(recordKept), "
                + "attention wakes \(attentionWakes), title wakes \(titleWakes), inputs kept \(inputsKept)"
        }
    }

    private static var measured: [Int: Round] = [:]

    static func round(others: Int) async throws -> Round {
        if let round = measured[others] { return round }
        let round = try await ActionWakesSession.open(others: others) { try await measure($0) }
        measured[others] = round
        print("WorkspaceSwitchSession \(others): \(round)")
        return round
    }

    private static func measure(_ session: ActionWakesSession) async throws -> Round {
        let (services, controller, store) = (session.services, session.controller, session.store)
        let hibernation = BrowserHibernation(cache: services.cache, memoryPressure: MemoryPressureEvents(source: ManualMemoryPressureSource()),
                                             lowPower: LowPowerMode(enabled: false))
        services.cache.hibernation = hibernation
        defer { hibernation.stop() }
        // Nothing is due within the test (an hour), and nothing freezes: each replan plans the same pages.
        hibernation.apply(BrowserHibernationSetting(mode: .minutes(60), freezeSeconds: nil, neighborRadius: 1))
        let presenter = Presenter()
        func mount(_ key: String) {
            guard services.cache.browsers[key] == nil else { return }
            services.cache.install(MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "http://127.0.0.1:9/\(key)"))), for: key)
        }
        // 50 hidden pages, each the first Chromium page of another workspace (none of them shown in this test).
        for workspace in (3...).lazy.filter({ $0 % 4 != 3 }).prefix(hiddenPages) {
            let key = try session.tab(ActionWakesSession.surface(workspace, 3)).id
            mount(key)
            services.cache.present(key, by: presenter, presence: .visible)
            services.cache.withdraw(key, by: presenter)
            try #require(services.cache.phase(of: key) == .mountedHidden, "fixture: hidden page \(key) is not hidden")
        }
        let otherKey = ActionWakesSession.key(2)
        let away = { SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(otherKey)), in: controller, services) }
        let back = { SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(ActionWakesSession.actedKey)), in: controller, services) }
        // Pane 11 shows its Chromium page; workspace 2's pane shows its first one, beside its second: each switch hides
        // a page in one workspace and changes the other's neighbors.
        let shown = try session.pane(ActionWakesSession.p1), page = try session.tab(ActionWakesSession.surface(1, 4)).id
        mount(page)
        shown.applySelection(StripTabID(page))
        shown.showSelected()
        await session.settle()
        try #require(shown.currentTabKey == page, "fixture: pane 11 does not show its page")
        away()
        await session.settle()
        let other = try #require(session.content.panes.values.first, "fixture: workspace 2 shows no pane")
        let (otherPage, neighbor) = (try session.tab(ActionWakesSession.surface(2, 3)).id, try session.tab(ActionWakesSession.surface(2, 4)).id)
        mount(otherPage)
        mount(neighbor)
        other.applySelection(StripTabID(otherPage))
        other.showSelected()
        await session.settle()
        try #require(other.currentTabKey == otherPage, "fixture: workspace 2 does not show its page")
        back()
        await session.settle()

        var round = Round()
        let saver = services.windows.recordSaver
        _ = saver.currentRecords()
        for step in [away, back] {
            await session.settle()
            let (runs, visits, builds) = (hibernation.replans.runs, hibernation.replans.visits, saver.recordBuilds)
            step()
            await session.settle()
            _ = saver.currentRecords() // the save after it (the window's own may have run in the settle)
            round.replans.append(hibernation.replans.runs - runs)
            round.visits.append(hibernation.replans.visits - visits)
            round.recordBuilds.append(saver.recordBuilds - builds)
        }
        try #require(controller.state.workspaceID == ActionWakesSession.actedKey, "fixture: the switch back showed \(controller.state.workspaceID ?? "nothing")")

        // The plan a full rebuild gives: every pane of both workspaces reports again, and one replan reads every page.
        let plan = { (hibernation.exemptions, hibernation.awakeNeighbors, hibernation.frozen) }
        let planned = plan()
        let parked = try #require(controller.parked[otherKey], "fixture: the window did not keep workspace 2 mounted")
        let actedPanes = try session.content.panes.values
        for pane in Array(actedPanes) + Array(parked.panes.values) { pane.noteNeighbors() }
        hibernation.replan()
        round.planKept = plan() == planned

        // The record saved after the switches, and the one a saver that never saved builds whole.
        let saved = saver.currentRecords(), whole = WindowRecordSaver(manager: services.windows).currentRecords()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        round.recordKept = try saved == whole && encoder.encode(saved) == encoder.encode(whole)

        // One change of what each observation reads, after 1 switch away and back and after 20.
        let p2 = try session.pane(ActionWakesSession.p2)
        let tabs = try [5, 6].map { try session.tab(ActionWakesSession.surface(1, $0)).id }
        func wakes(_ change: Int) async throws {
            let attention = try await session.measure {
                p2.applySelection(StripTabID(tabs[change % 2]))
                p2.showSelected()
            }
            round.attentionWakes.append(attention.wakes.filter { $0.key.hasPrefix("CmuxNextApp/WorkspaceContentController.swift") }.values.reduce(0, +))
            let acted = ActionWakesSession.tree(others: 0).workspaces[0]
            let renamed = WorkspaceSnapshot(id: acted.id, key: acted.key, name: "acted \(change)", screens: acted.screens)
            let title = try await session.measure {
                session.apply([.workspaceRenamed(WorkspaceDelta(workspace: ActionWakesSession.handle, index: nil, entity: renamed,
                                                                workspaceRevision: store.workspaceRevision + 1))])
            }
            round.titleWakes.append(title.wakes.filter { $0.key.hasPrefix("CmuxNextDesign/WindowListTitle.swift") }.values.reduce(0, +))
        }
        try await wakes(1)
        for _ in 0..<19 {
            away()
            await session.settle()
            back()
            await session.settle()
        }
        try await wakes(2)

        // The record's inputs no step above changes, one at a time: the saved record changes and is the whole build's.
        func kept(_ change: () -> Void) async throws -> Bool {
            let before = saver.currentRecords()
            change()
            await session.settle()
            services.windows.captureGeometry() // as a save does: the window's frame into the registry
            let saved = saver.currentRecords(), whole = WindowRecordSaver(manager: services.windows).currentRecords()
            return try saved != before && saved == whole && encoder.encode(saved) == encoder.encode(whole)
        }
        let frame = try #require(controller.window?.frame, "fixture: the session has no window")
        round.inputsKept.append(try await kept { controller.state.sidebarWidth = (controller.state.sidebarWidth ?? 240) + 24 })
        round.inputsKept.append(try await kept { controller.window?.setFrame(frame.insetBy(dx: 16, dy: 16), display: false) })
        round.inputsKept.append(try await kept {
            var docks = controller.state.docks
            docks.dock(otherKey, at: .bottom) // hidden at once: kept in the record, not placed
            _ = docks.toggle(.bottom)
            controller.state.docks = docks
        })
        round.inputsKept.append(try await kept {
            p2.applySelection(StripTabID(tabs[1]))
            p2.showSelected()
        })
        return round
    }

    @Test(.timeLimit(.minutes(15)))
    func aSwitchLeavesTheSameInALargeSessionAsInASmallOne() async throws {
        let small = try await Self.round(others: Self.small)
        let large = try await Self.round(others: Self.large)
        #expect(small == large, "a switch away and back with \(Self.small) other workspaces: \(small); with \(Self.large): \(large)")
    }

    @Test(.timeLimit(.minutes(15)), arguments: [small, large])
    func aSwitchReplansOnceBuildsNoRecordAndArmsNothingNew(_ others: Int) async throws {
        let round = try await Self.round(others: others)
        #expect(round.replans == [1, 1], "a switch away and back replanned \(round.replans) times, not once per switch")
        #expect(round.visits.allSatisfy { $0 >= Self.hiddenPages }, "a replan read \(round.visits) pages, not every hidden page")
        #expect(round.planKept, "a full rebuild after the switches changed the hibernation plan")
        #expect(round.recordBuilds == [0, 0], "a switch away and back built \(round.recordBuilds) window records whole")
        #expect(round.recordKept, "the record saved after a switch is not the record a full build gives")
        #expect(round.inputsKept == [true, true, true, true],
                "after a change of the sidebar width, the frame, a dock, a remembered tab, the saved record kept up: \(round.inputsKept)")
        #expect(round.attentionWakes.count == 2 && round.attentionWakes[0] > 0 && round.attentionWakes[0] == round.attentionWakes[1],
                "one tab selection woke \(round.attentionWakes) attention trackings after 1 and after 20 switches away and back")
        #expect(round.titleWakes.count == 2 && round.titleWakes[0] > 0 && round.titleWakes[0] == round.titleWakes[1],
                "one rename woke \(round.titleWakes) window title trackings after 1 and after 20 switches away and back")
    }

    // MARK: A parked chat in a pane's motion

    /// A page that shares its pane's tab row (a chat), counting each change of its size.
    final class RowChat: NSView, PaneParkableContent, PaneTabRowSharing {
        private(set) var resizes = 0
        var tabRowToolsWidth: CGFloat? { 0 }
        var tabRowToolsNeed: CGFloat? { 0 }
        var onTabRowToolsChange: (() -> Void)?
        func setTabRow(height: CGFloat, trailingInset: CGFloat) {}
        override func setFrameSize(_ newSize: NSSize) {
            if newSize != frame.size { resizes += 1 }
            super.setFrameSize(newSize)
        }
    }

    /// A chat parked in pane 11 while the pane springs wider (Ctrl-Shift-L): no resize in any frame of the spring (each
    /// was a synchronous Chromium resize of a page nobody sees), its size at the landing, and its show sets no size.
    /// Parked again, the pane springs back and the chat shows in a frame of that spring: it shows at the size it shows at
    /// then, never at the one it was parked at.
    @Test(.timeLimit(.minutes(5)))
    func aParkedChatTakesItsSizeWhenAMotionLandsAndShowsAtIt() async throws {
        try await ActionWakesSession.open(others: 1) { session in
            let content = try session.content, root = content.layoutView
            let pane = try session.pane(ActionWakesSession.p1), view = pane.view
            let id = try #require(content.panes.first { $0.value === pane }?.key, "fixture: pane 11 has no layout id")
            // The workspace's layout motion observer is armed after its first frame (`refillPaneSpare`).
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in AfterFrameCommit().run { done.resume() } }
            let chat = RowChat()
            view.install(chat)
            view.retire(chat)
            view.needsLayout = true
            root.layoutSubtreeIfNeeded()
            try #require(chat.isHidden && chat.frame == view.parkedFrame(of: chat), "fixture: the chat is not parked at its size")
            root.context.reduceMotionOverride = false
            root.driver.isManual = true
            // The work the app runs after each frame's commit (`LayoutViewContext.afterCommit`): a key press holds each
            // pane's content area to the landing and lets it go after the landing frame's commit, where the parked chat
            // takes its size (`PaneHostView.releaseHeldContent`, then `PaneContentView.layout`).
            var committed: [@MainActor () -> Void] = []
            root.context.afterCommit = { committed.append($0) }

            /// Runs the spring `frames` frames (to its landing when nil), each with its commit; the chat's resizes in
            /// frames of the motion and in commits while it still moves.
            func spring(frames limit: Int? = nil) -> (inMotion: Int, landed: Bool) {
                var inMotion = 0
                for _ in 0..<(limit ?? 240) {
                    let before = chat.resizes
                    let moving = root.advanceFrame(1.0 / 120)
                    root.layoutSubtreeIfNeeded()
                    let framed = chat.resizes - before, stillMoving = root.isInLayoutMotion, atCommit = chat.resizes
                    let work = committed
                    committed = []
                    for run in work { run() } // a loop on the main actor (a forEach closure here is not)
                    if !work.isEmpty { root.layoutSubtreeIfNeeded() }
                    guard moving else { return (inMotion, true) }
                    inMotion += framed + (stillMoving ? chat.resizes - atCommit : 0)
                }
                return (inMotion, false)
            }

            let width = view.bounds.width
            try #require(PaneResize.press(id, .right, model: content.layoutModel, view: root), "fixture: the press did not resize pane 11")
            let wider = spring()
            try #require(wider.landed && view.bounds.width != width, "fixture: the spring did not land at a new width")
            #expect(wider.inMotion == 0, "the parked chat was resized \(wider.inMotion) times in the spring's frames")
            #expect(chat.frame == view.parkedFrame(of: chat),
                    "the parked chat does not have its size after the landing (its content area still held: \(view.contentHost.isHolding))")
            let rested = chat.resizes
            view.install(chat)
            #expect(chat.resizes == rested, "the show of a chat parked at its size resized it")

            view.retire(chat)
            let parkedSize = chat.frame.size
            try #require(PaneResize.press(id, .left, model: content.layoutModel, view: root), "fixture: the second press did not resize pane 11")
            let midway = spring(frames: 4)
            try #require(!midway.landed && root.isInLayoutMotion, "fixture: the second spring landed within 4 frames")
            #expect(midway.inMotion == 0, "the parked chat was resized \(midway.inMotion) times in the second spring's frames")
            view.install(chat)
            let expected = view.parkedFrame(of: chat).map { $0 == view.contentHost.bounds ? view.contentHost.contentBounds(for: chat) : $0 }
            #expect(chat.frame == expected, "the chat shown in a frame of the spring is \(chat.frame), not \(expected.map(String.init(describing:)) ?? "-")")
            #expect(chat.frame.size != parkedSize, "the chat shown in a frame of the spring kept the size it was parked at")
            _ = spring()
        }
    }

    /// Pane p1 is a pane as the app builds it (`PaneContentView`); the others are empty.
    final class ChatPane: LayoutPaneContentProvider {
        let view = PaneContentView(stripModel: TabStripModel())
        func makeContentView(for pane: LayoutPaneID) -> NSView { pane == "p1" ? view : NSView() }
    }

    /// A chat parked in p1 while a person drags p1's split divider, then its column's edge, stops and lets go: the
    /// release springs nothing, so no layout motion starts or lands. No resize in a frame of the drag, the size it shows
    /// at once the drag ended, and a show that sets no size (it kept its old size, and its show resized its page).
    @Test func aParkedChatTakesItsSizeWhenADragEndsWithNoSpring() throws {
        try parkedChatAfterDrag(.split("r"))
        try parkedChatAfterDrag(.columnEdge("c1"))
    }

    private func parkedChatAfterDrag(_ kind: DividerHandleView.Kind) throws {
        _ = NSApplication.shared
        let model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .columns([
            LayoutColumn(id: "c1", width: 0.45, root: .split("r", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))),
            LayoutColumn(id: "c2", width: 0.45, root: .leaf("p3")),
        ]))], activeScreenID: "s", focusedPane: "p1")
        let panes = ChatPane(), view = panes.view
        let root = LayoutRootView(model: model, contentProvider: panes)
        root.context.reduceMotionOverride = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        root.driver.isManual = true
        let chat = RowChat()
        view.install(chat)
        view.retire(chat)
        view.needsLayout = true
        root.layoutSubtreeIfNeeded()
        let before = try #require(view.parkedFrame(of: chat))
        try #require(chat.isHidden && chat.frame == before, "fixture \(kind): the chat is not parked at its size")
        var heard: [Bool] = []
        let motion = root.observeLayoutMotion { heard.append($0) }
        defer { _ = motion }

        let screen = try #require(root.screenViews["s"])
        let line: CGRect? = if case .columnEdge = kind {
            screen.geometry.columns["c1"].map { CGRect(x: $0.maxX, y: $0.minY, width: root.context.style.stripGap, height: $0.height) }
        } else { screen.geometry.dividers.first { $0.id == "r" }?.frame }
        let grab = try #require(line, "fixture: no \(kind) to drag"), shift = screen.scrolls(kind) ? screen.stripShift : 0
        func point(_ dx: CGFloat) -> NSPoint { screen.convert(CGPoint(x: grab.midX + shift + dx, y: grab.midY), to: nil) }
        let resizes = chat.resizes
        screen.handleDrag(kind: kind, event: .began(point(0), []))
        for move in 1...5 {
            screen.handleDrag(kind: kind, event: .moved(point(-8 * CGFloat(move)), []))
            root.syncWithModel()
            _ = root.advanceFrame(1.0 / 120)
            root.layoutSubtreeIfNeeded()
        }
        #expect(chat.resizes == resizes, "\(kind): the parked chat was resized \(chat.resizes - resizes) times in the drag's frames")
        // The pointer stopped a second before it let go: the release has no velocity to spring with.
        screen.activeDrag?.pointer?.time -= 1
        screen.handleDrag(kind: kind, event: .ended(point(-40), []))
        root.syncWithModel()
        root.layoutSubtreeIfNeeded()
        var frames = 0
        while frames < 240, root.advanceFrame(1.0 / 120) {
            root.layoutSubtreeIfNeeded()
            frames += 1
        }
        root.layoutSubtreeIfNeeded()
        try #require(heard.isEmpty, "fixture \(kind): the release started a layout motion (\(heard))")
        let after = try #require(view.parkedFrame(of: chat))
        try #require(after.width < before.width, "fixture \(kind): the drag did not narrow p1 (\(before.width) -> \(after.width))")
        #expect(chat.frame == after, "\(kind): the parked chat is \(chat.frame) after the drag, not \(after)")
        let rested = chat.resizes
        view.install(chat)
        #expect(chat.resizes == rested, "\(kind): the show of the parked chat resized it")
    }
}
