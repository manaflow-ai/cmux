import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Two New Tab keys, and the second lands in the one step where the records already hold the first key's tab in
/// place of its stand-in while the pane's strip still shows that stand-in, selected. The second key's own apply
/// then lists the first tab and the second stand-in together.
///
/// Want: the second stand-in is selected (the person's newer key), directly after the first new tab, and the first
/// tab is in its stand-in's place. Not asked here: which tab the pane shows. Both keys are in one frame of the app,
/// and a frame shows one new surface (`ContentPresentationScheduler.showNow`): the second stand-in's content is
/// queued for the next frame, which this test does not run.
///
/// 2026-12-08: the strip pairs a stand-in with the tab it became in every apply (it did so only when one stand-in
/// left as one tab arrived), and with the pair it handed the selection on by setting the pane's wait to the tab's
/// surface. In this apply that took the wait of the second stand-in: the pane selected the first new tab again,
/// and the second stand-in's open, which finds its stand-in by that wait, did not place it, so it stayed at the
/// pane's end. Seen at the shared head against a daemon as
/// `NewTabCloseInterleaveOrderTests/closingTheFirstOfTwoNewTabsKeepsTheSecondInItsSlot(when: .daemonTab)`, which
/// meets this step by timing; here the step is made by hand.
///
/// One pane in a window with no daemon, as `NewTabStandInsAnsweredTogetherTests`. No wait: each step is one call,
/// and the pane's own observation of the store cannot run before the test's next line.
@Suite(.closesItsWindows)
@MainActor struct NewTabKeyBesideAnAnswerTests {
    private static func tree(_ surfaces: [UInt64]) -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: surfaces.map { TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~") })
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-tab-key-beside-an-answer-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    /// A New Tab key in `pane`: its stand-in tab (a New Tab page) shows and is selected at once. Returns the
    /// stand-in's tab id and its creation's transaction.
    private static func newTab(in pane: PaneController, store: DaemonStore) -> (id: String, transaction: ClientTransactionID) {
        let provisional = ProvisionalTab()
        var page = TabSnapshot(surface: provisional.surface, tabResourceID: ResourceID(rawValue: provisional.id),
                               kind: .conversation, title: "about:blank", browserRenderer: "frontend")
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
        let transaction = ClientTransactionID.generate()
        store.intend(.createTab(pane: pane.pane.handle, provisional: page), transaction: transaction)
        pane.selectWhenReported(surface: provisional.surface)
        return (provisional.id, transaction)
    }

    /// One pane with the tabs of surfaces 1 and 2, shown in a window with no daemon.
    @MainActor
    private final class Shown {
        let services: AppServices
        let store: DaemonStore
        let model: PaneModel
        let state: WindowState
        let pane: PaneController
        let window: NSWindow

        init() throws {
            _ = NSApplication.shared
            let services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.daemon.store
            store.connectionState = .connected(try NewTabKeyBesideAnAnswerTests.connected())
            store.apply(snapshot: NewTabKeyBesideAnAnswerTests.tree([1, 2]))
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
            let state = WindowState(record: record)
            let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services, state: state)
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 300), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
            window.contentView = pane.view
            window.orderFrontRegardless()
            pane.syncStripFromStore()
            pane.view.layoutSubtreeIfNeeded()
            self.services = services
            self.store = store
            self.model = model
            self.state = state
            self.pane = pane
            self.window = window
        }

        func close() {
            pane.teardown()
            window.close()
        }
    }

    @Test func aNewTabKeyBeforeThePaneAppliesTheAnswerOfTheOneBeforeKeepsItsSelectionAndItsSlot() throws {
        let fixture = try Shown()
        defer { fixture.close() }
        let (services, store, model, pane) = (fixture.services, fixture.store, fixture.model, fixture.pane)
        let start = pane.orderedIDs.map(\.rawValue)
        try #require(start.count == 2, "setup: the strip of the start is \(start)")

        // The first key: its stand-in shows directly after the pane's first tab, selected.
        try #require(NewTabSuccession.begin(after: start[0], in: model, services: services) != nil, "setup: the open of the first new tab did not start")
        let first = Self.newTab(in: pane, store: store)
        let afterFirst = pane.orderedIDs.map(\.rawValue)
        try #require(afterFirst == [start[0], first.id, start[1]], "setup: the first stand-in is not directly after the first tab: \(afterFirst)")
        try #require(pane.stripModel.selectedID?.rawValue == first.id, "setup: the first stand-in is not selected")

        // The records name the first creation's tab and list it in the stand-in's place. The pane has not applied
        // that yet: its strip still shows the stand-in, selected.
        ProvisionalTab.created(first.transaction, surface: SurfaceID(rawValue: 3), in: store)
        store.apply(snapshot: Self.tree([1, 2, 3]))
        let made = try #require(store.tab(surface: SurfaceID(rawValue: 3)), "setup: the store has no tab for the first creation")
        let records = model.tabs.map(\.id)
        try #require(!records.contains(first.id), "setup: the first stand-in is still in the records: \(records)")
        try #require(pane.stripModel.selectedID?.rawValue == first.id, "setup: the pane applied the change before the second key")

        // The second key, in that step. Its tab goes directly after the pane's current tab, which the app reads from
        // the strip: the first stand-in's id. The key's own apply is the pane's first apply of the first answer too.
        try #require(NewTabSuccession.begin(after: first.id, in: model, services: services) != nil, "setup: the open of the second new tab did not start")
        let second = Self.newTab(in: pane, store: store)

        let strip = pane.orderedIDs.map(\.rawValue)
        let selected = pane.stripModel.selectedID?.rawValue ?? "none"
        #expect(selected == second.id, "the pane selects \(selected), want the second stand-in \(second.id) (the first new tab is \(made.id)); strip \(strip)")
        let want = [start[0], made.id, second.id, start[1]]
        #expect(strip == want, "the strip lists \(strip), want \(want): the first tab in its stand-in's place and the second stand-in directly after it")
    }
}
