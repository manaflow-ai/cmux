import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/74258: with `tabs.newTabPosition` at the start, Cmd-T's tab showed at the
/// start, jumped to the end, then went back to the start. The daemon appends a new tab; the strip shows it in its slot
/// (`NewTabSuccession`) while `NewTabSlot` moves it there. That open ended at its 500 ms answer limit, or 2 s after the
/// answer, even while the move had not landed: on a loaded Mac the strip then showed the daemon's order (the tab last)
/// until the move landed. An open that `NewTabSlot` places now holds the tab in its slot until the move ends.
///
/// One pane in a window with no daemon; the daemon's order is the test's snapshot, which never changes, as for a move
/// that has not landed.
@Suite(.closesItsWindows, .serialized)
@MainActor struct NewTabKeepsItsSlotWhileItsMoveWaitsTests {
    private static func tree(_ surfaces: [UInt64]) -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: surfaces.map { TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~") })
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-tab-keeps-its-slot-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    @MainActor
    private final class Shown {
        let services: AppServices
        let store: DaemonStore
        let model: PaneModel
        let pane: PaneController
        let window: NSWindow

        init() throws {
            _ = NSApplication.shared
            let services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.daemon.store
            store.connectionState = .connected(try NewTabKeepsItsSlotWhileItsMoveWaitsTests.connected())
            store.apply(snapshot: NewTabKeepsItsSlotWhileItsMoveWaitsTests.tree([1, 2]))
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
            let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services,
                                      state: WindowState(record: record))
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 300), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
            window.contentView = pane.view
            window.orderFrontRegardless()
            pane.syncStripFromStore()
            (self.services, self.store, self.model, self.pane, self.window) = (services, store, model, pane, window)
        }

        func close() {
            pane.teardown()
            window.close()
        }

        var strip: [String] { pane.orderedIDs.map(\.rawValue) }
    }

    /// A new tab at the start whose move has not landed past both limits: the strip shows it once, at the start, the whole
    /// time; never at the end (where the daemon lists it) in between.
    @Test func aPlacedNewTabStaysInItsSlotPastTheAnswerAndOrderLimits() async throws {
        let fixture = try Shown()
        defer { fixture.close() }
        let (services, store, model, pane) = (fixture.services, fixture.store, fixture.model, fixture.pane)
        let start = fixture.strip
        try #require(start.count == 2, "setup: the strip of the start is \(start)")

        // Cmd-T with the start setting: NewTabSlot begins the open and holds it for its move.
        let open = try #require(NewTabSuccession.begin(after: nil, in: model, services: services), "setup: the open did not start")
        NewTabSuccession.moving(open, in: model)
        // The daemon makes the tab at the end of its pane (surface 3), and its answer names it.
        pane.selectWhenReported(surface: SurfaceID(rawValue: 3))
        NewTabSuccession.made(SurfaceID(rawValue: 3), in: model, by: open)
        store.apply(snapshot: Self.tree([1, 2, 3]))
        let made = try #require(store.tab(surface: SurfaceID(rawValue: 3)), "setup: the store has no new tab")
        pane.syncStripFromStore()
        let want = [made.id] + start
        try #require(fixture.strip == want, "setup: the new tab is not shown at the start: \(fixture.strip)")

        // Past the answer limit (500 ms) and the order limit (2 s), with the move still out: the daemon still lists it last.
        try await Task.sleep(for: NewTabSuccession.orderLimit + .milliseconds(600))
        pane.syncStripFromStore()
        #expect(NewTabSuccession.isOpen(in: model), "the open ended while its move was still out")
        #expect(fixture.strip == want, "the strip lists \(fixture.strip), want \(want): the new tab jumped to the end")

        // The move ends: the open ends by the order limit from then, as before.
        NewTabSuccession.moving(open, in: model, ended: true)
        #expect(NewTabSuccession.isOpen(in: model))
    }

    /// An open that no move holds still ends at its answer limit, as before (and shows this fixture sees the limit).
    @Test func anOpenNoMoveHoldsEndsAtItsAnswerLimit() async throws {
        let fixture = try Shown()
        defer { fixture.close() }
        let (services, store, model, pane) = (fixture.services, fixture.store, fixture.model, fixture.pane)
        let start = fixture.strip
        _ = try #require(NewTabSuccession.begin(after: nil, in: model, services: services), "setup: the open did not start")
        try await Task.sleep(for: NewTabSuccession.answerLimit + .milliseconds(300))
        #expect(!NewTabSuccession.isOpen(in: model), "an open with no move outlived its answer limit")
        store.apply(snapshot: Self.tree([1, 2, 3]))
        pane.syncStripFromStore()
        let made = try #require(store.tab(surface: SurfaceID(rawValue: 3)))
        #expect(fixture.strip == start + [made.id], "the strip lists \(fixture.strip)")
    }
}
