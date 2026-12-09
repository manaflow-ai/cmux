import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A new tab's stand-in gives its cell to the daemon's tab in every order the two can reach the pane (Leo 2026-12-09, in
/// short: a new tab sometimes opens with a 4-part animation; slow his clip down and redline every frame). His clip: the new
/// tab at its place, then narrowed to "Ne", then right of its slot over its neighbour, then back. A strip that is not told
/// the daemon's tab is the stand-in's shows exactly that: the stand-in closes in place while the daemon's tab opens as a new
/// one, beside it or over it (`TabStripNewTabOnceTests`, unpaired cases).
///
/// Each case drives one New Tab key in a pane with no daemon (as `NewTabKeyBesideAnAnswerTests`), lets the reply and the
/// records arrive in its order, applies the pane after each step, and wants: the daemon's tab in the stand-in's cell (the same
/// `TabCell`), never both listed in one apply, and the tab in the stand-in's slot.
@Suite(.serialized, .closesItsWindows)
@MainActor struct NewTabStandInHandOverOrderTests {
    enum Order: String, CaseIterable, CustomTestStringConvertible {
        /// The reply names the tab, then the records list it.
        case replyFirst
        /// The records list the daemon's tab, then the reply names it.
        case recordsFirst
        /// Both in one step.
        case together
        /// The records list it after the open's answer limit, then the reply.
        case recordsFirstLate
        /// The reply after the open's answer limit, then the records.
        case replyFirstLate
        /// The reply after the open's keep limit (`NewTabSuccession.orderLimit`, a slow daemon), then the records.
        case replyFirstAfterTheKeepLimit
        var testDescription: String { rawValue }
        var late: Bool { self == .recordsFirstLate || self == .replyFirstLate }
        var slow: Bool { self == .replyFirstAfterTheKeepLimit }
    }

    private static func tree(_ surfaces: [UInt64]) -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: surfaces.map { TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~") })
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-tab-stand-in-hand-over-order-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    @Test(arguments: Order.allCases)
    func theDaemonsTabTakesTheStandInsCellInEveryOrder(_ order: Order) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        // Five tabs, the third selected: a new tab opens mid-strip, as in the clip.
        store.apply(snapshot: Self.tree([1, 2, 4, 5, 6]))
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 1000, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        pane.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 300)
        window.contentView = pane.view
        window.orderFrontRegardless()
        defer { pane.teardown(); window.close() }
        pane.syncStripFromStore()
        pane.view.layoutSubtreeIfNeeded()
        let start = pane.orderedIDs.map(\.rawValue)
        try #require(start.count == 5, "setup: the strip of the start is \(start)")

        // The key: the stand-in right after the third tab, selected.
        try #require(NewTabSuccession.begin(after: start[2], in: model, services: services) != nil, "setup: the open did not start")
        let provisional = ProvisionalTab()
        var page = TabSnapshot(surface: provisional.surface, tabResourceID: ResourceID(rawValue: provisional.id), kind: .conversation, title: "about:blank", browserRenderer: "frontend")
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
        let transaction = ClientTransactionID.generate()
        store.intend(.createTab(pane: model.handle, provisional: page), transaction: transaction)
        pane.selectWhenReported(surface: provisional.surface)
        pane.syncStripFromStore()
        let standIn = provisional.id
        let opened = pane.orderedIDs.map(\.rawValue)
        try #require(opened == [start[0], start[1], start[2], standIn, start[3], start[4]], "setup: the stand-in is not after the third tab: \(opened)")
        let cell = try #require(pane.view.stripView.cells[StripTabID(standIn)], "setup: the stand-in has no cell")

        var steps: [[String]] = []
        // The pane's apply, then the strip's own sync of its model (a turn later in the app).
        func apply() async throws {
            pane.syncStripFromStore()
            steps.append(pane.orderedIDs.map(\.rawValue))
            pane.view.stripView.syncFromModel()
            try await Task.sleep(for: .milliseconds(20))
        }
        func reply() { ProvisionalTab.created(transaction, surface: SurfaceID(rawValue: 7), in: store) }
        func records() { store.apply(snapshot: Self.tree([1, 2, 4, 7, 5, 6])) }
        if order.late { try await Task.sleep(for: .milliseconds(650)); try await apply() }
        if order.slow { try await Task.sleep(for: .milliseconds(2300)); try await apply() }
        switch order {
        case .replyFirst, .replyFirstLate, .replyFirstAfterTheKeepLimit: reply(); try await apply(); records(); try await apply()
        case .recordsFirst, .recordsFirstLate: records(); try await apply(); reply(); try await apply()
        case .together: reply(); records(); try await apply()
        }
        let made = try #require(store.tab(surface: SurfaceID(rawValue: 7)), "the store has no tab for the creation")
        let trace = steps.map { $0.map { $0 == standIn ? "S" : $0 == made.id ? "T" : "." }.joined() }.joined(separator: " → ")
        #expect(steps.allSatisfy { !($0.contains(standIn) && $0.contains(made.id)) }, "the stand-in and the daemon's tab showed together: \(trace)")
        #expect(pane.view.stripView.cells[StripTabID(made.id)] === cell, "the daemon's tab did not take the stand-in's cell: \(trace)")
        // At every apply the new tab (its stand-in, then the daemon's) is in the slot after the third tab: never at the end first.
        #expect(steps.allSatisfy { $0.firstIndex { $0 == standIn || $0 == made.id } == 3 }, "the new tab left its slot at an apply: \(trace)")
        let end = pane.orderedIDs.map(\.rawValue)
        #expect(end == [start[0], start[1], start[2], made.id, start[3], start[4]], "the new tab is not in the stand-in's slot: \(trace)")
        print("ORDER \(order.rawValue): \(trace)")
    }
}
