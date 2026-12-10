import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// TERMINAL CREATE COST (STATUS 11073, 11080): New Terminal Tab (Ctrl-`, `newSurface`) reached its committed frame
/// in about 27 ms p50 and 30 ms p95 on the fleet (cmux19, Release), against the 10 ms action budget. The key's
/// turn put the stand-in tab in the store and selected it (instant create), and then also made the stand-in's
/// Ghostty surface, its host view and its terminal session, in that same turn. As Chrome shows a new tab's strip
/// item before its renderer attaches, the key's frame now shows the stand-in tab selected and makes no terminal, and
/// its terminal is made right after that frame committed (`AfterFrameCommit`), with no task, timer or wait.
/// What the pane shows in the key's frame changed since: it showed its themed pane, bare, and now keeps the tab it
/// showed until the new terminal's first frame (`PaneStandInPlace`); the cost contract above is unchanged.
@Suite(.closesItsWindows)
@MainActor struct NewTerminalTabKeyFrameTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-terminal-key-frame-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    /// Waits until the main run loop's pass has committed, so work after a frame's commit has run (the signal
    /// `AfterFrameCommit` uses: a one-shot before-waiting observer after every other observer of the pass).
    private static func nextCommittedPass() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue,
                                                              false, CFIndex.max) { _, _ in
                done.resume()
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode.commonModes)
        }
    }

    /// Whether the pane's content area shows nothing a person can read: no view on screen in it (not hidden, not
    /// clear) is a terminal that has shown a frame.
    private static func showsBare(_ pane: PaneController) -> Bool {
        !pane.view.contentHost.subviews.contains { view in
            guard !view.isHidden, view.alphaValue > 0, let host = view as? TerminalHostView else { return false }
            return !TerminalFirstFrame.awaits(host)
        }
    }

    /// Ghostty's present callback for `session`: a frame its renderer drew became its layer's contents.
    private static func showsAFrame(_ session: TerminalSession) {
        session.surfaceView.bridge.takeUnretainedValue().presents.record(
            TerminalPresents.Present(widthPixels: 1800, heightPixels: 800, reason: .content, sequence: 1, hostTime: 1))
    }

    @Test func theKeysTurnSelectsTheStandInAndMakesItsTerminalRightAfterTheKeysFrame() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        store.apply(snapshot: Self.tree())
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let shell = try #require(store.tab(surface: SurfaceID(rawValue: 1)))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
        defer { pane.teardown() }
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        window.contentView = pane.view
        window.orderFrontRegardless()
        state.selection.select(shell.id, in: pane.paneKey)
        pane.syncStripFromStore()
        pane.view.layoutSubtreeIfNeeded()
        for _ in 0..<12 where services.cache.existingTerminal(shell.id) == nil { await Self.nextCommittedPass() }
        let before = try #require(services.cache.existingTerminal(shell.id), "the shown terminal has no view: the test no longer reaches the case").session

        // The key's turn, as `PaneController.newTerminalTabNow` runs it: the stand-in in the store, then selected.
        let standIn = ProvisionalTab()
        defer { services.cache.release(standIn.id) }
        store.intend(.createTab(pane: model.handle, provisional: standIn.terminal(TerminalID.generate(), cwd: nil)),
                     transaction: ClientTransactionID.generate())
        pane.selectWhenReported(surface: standIn.surface)

        try #require(pane.stripModel.selectedID?.rawValue == standIn.id, "the key's turn did not select the stand-in")
        #expect(pane.currentTabKey == standIn.id, "the pane's tab is still the one from before the key")
        #expect(services.cache.existingTerminal(standIn.id) == nil,
                "the key's turn made the stand-in's Ghostty surface, host view and session (15-20 ms of the 10 ms budget)")
        #expect(pane.view.content is PaneStandInPlace && pane.view.paintHold.kept === before.view,
                "the key's frame does not keep the terminal the pane showed: it shows the pane bare")

        // The key's frame commits; the terminal is made right after it (or at the next display frame when a surface was
        // already made in this one: one per frame), and the pane shows it.
        for _ in 0..<12 where services.cache.existingTerminal(standIn.id).map({ pane.view.content !== $0.session.view }) ?? true { await Self.nextCommittedPass() }
        let entry = try #require(services.cache.existingTerminal(standIn.id), "no terminal for the stand-in after its key's frame")
        #expect(pane.view.content === entry.session.view, "the pane does not show the stand-in's terminal after its key's frame")
        #expect(pane.currentTabKey == standIn.id)
    }

    /// A new terminal tab's page was blank from its key's frame on. The rule: never an empty pane; what a pane showed
    /// stays until the new content can be drawn. The key's frame showed the pane's bare ground, since the stand-in's
    /// terminal is made after it, and the frames after showed that terminal's ground with no text and no cursor until
    /// its renderer's first frame. The pane keeps the terminal it showed through all of them. Counts only: of the
    /// key's frame and the frames after it, to the new terminal's first frame, how many show no terminal's frame.
    @Test func aNewTerminalTabNeverShowsItsPaneBare() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        store.apply(snapshot: Self.tree())
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let shell = try #require(store.tab(surface: SurfaceID(rawValue: 1)))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
        defer { pane.teardown() }
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        window.contentView = pane.view
        window.orderFrontRegardless()
        state.selection.select(shell.id, in: pane.paneKey)
        pane.syncStripFromStore()
        pane.view.layoutSubtreeIfNeeded()
        for _ in 0..<12 where services.cache.existingTerminal(shell.id) == nil { await Self.nextCommittedPass() }
        let before = try #require(services.cache.existingTerminal(shell.id), "the shown terminal has no view: the test no longer reaches the case").session
        pane.view.paintHold.clock = ManualClock() // a hold's limit never passes by itself here: only a frame ends a hold
        Self.showsAFrame(before) // the terminal the pane shows has drawn
        try #require(!Self.showsBare(pane), "the rig's pane shows no terminal with a frame before the key")

        // The key's turn, as `PaneController.newTerminalTabNow` runs it: the stand-in in the store, then selected.
        let standIn = ProvisionalTab()
        defer { services.cache.release(standIn.id) }
        store.intend(.createTab(pane: model.handle, provisional: standIn.terminal(TerminalID.generate(), cwd: nil)),
                     transaction: ClientTransactionID.generate())
        pane.selectWhenReported(surface: standIn.surface)
        try #require(pane.stripModel.selectedID?.rawValue == standIn.id, "the key's turn did not select the stand-in")

        var bare = 0, frames = 0
        func look() { frames += 1; if Self.showsBare(pane) { bare += 1 } }
        look() // the key's frame
        for _ in 0..<12 where services.cache.existingTerminal(standIn.id) == nil { await Self.nextCommittedPass(); look() }
        let made = try #require(services.cache.existingTerminal(standIn.id), "no terminal for the stand-in after its key's frame").session
        for _ in 0..<3 { await Self.nextCommittedPass(); look() } // its terminal is made and has shown no frame yet
        Self.showsAFrame(made) // its renderer's first frame
        for _ in 0..<24 where pane.view.paintHold.kept != nil { made.surfaceView.framePresenter?.pass(); await Self.nextCommittedPass() }
        look()
        #expect(bare == 0, "\(bare) of \(frames) frames, from the key's frame to the new terminal's first, showed the pane with no terminal's frame in it")
        #expect(pane.view.content === made.view && pane.view.paintHold.kept == nil, "the new terminal does not show alone after its first frame")
    }
}
