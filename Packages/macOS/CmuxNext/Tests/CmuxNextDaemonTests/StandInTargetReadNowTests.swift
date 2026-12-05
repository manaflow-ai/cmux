import Foundation
import Testing
@testable import CmuxNextDaemon

/// cmux#74465: a Cloud chat's Terminal opens beside the chat in a new split, and its remote-terminal tab is made there
/// only once the Cloud machine made the terminal. The tab named the split's stand-in, and the connection refused it ("This
/// pane is still opening; try again in a moment"). Read that late, the stand-in no longer traces to the daemon's pane
/// either: the split's create has left the log by then. ``DaemonStore/daemonTargetReadNow(_:)`` reads what made the
/// stand-in in the turn the person pressed, so the late create names the daemon's pane.
@MainActor
struct StandInTargetReadNowTests {
    private static let pane = PaneID(rawValue: 3)
    private static let daemonPane = PaneID(rawValue: 9)
    private static let key = WorkspaceKey(rawValue: "00000000-0000-4000-8000-000000000074")
    private static let target = PaneSnapshot(id: pane, resourceID: ResourceID(rawValue: "pane_00000000000000000000000000000003"),
                                             tabs: [TabSnapshot(surface: SurfaceID(rawValue: 4))])

    private static func workspace(layout: LayoutNode, panes: [PaneSnapshot]) -> WorkspaceSnapshot {
        WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: key, name: "1",
                          screens: [ScreenSnapshot(id: ScreenID(rawValue: 2), active: true, activePane: pane, layout: layout, panes: panes)])
    }

    private static func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 1, workspaces: [workspace(layout: .leaf(pane), panes: [target])]))
        return store
    }

    /// The daemon's answer to the split: its pane under the split's public pane id, with the split's tab.
    private static func splitMade(_ provisional: ProvisionalPane) -> DaemonTree {
        let layout = LayoutNode.split(id: SplitID(rawValue: 20), resourceID: ResourceID(rawValue: provisional.splitID),
                                      direction: .right, ratio: 0.5, a: .leaf(pane), b: .leaf(daemonPane))
        let made = PaneSnapshot(id: daemonPane, resourceID: ResourceID(rawValue: provisional.paneID),
                                tabs: [TabSnapshot(surface: SurfaceID(rawValue: 7), tabResourceID: ResourceID(rawValue: provisional.tabID))])
        return DaemonTree(workspaceRevision: 2, workspaces: [workspace(layout: layout, panes: [target, made])])
    }

    @Test func aStandInReadAtThePressNamesTheDaemonsPaneAfterTheSplitSettled() async throws {
        let store = Self.store()
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitPane(pane: Self.pane, direction: .right, ratio: 0.5, provisional: provisional), transaction: transaction)
        #expect(store.panesByHandle[provisional.handle] != nil, "the split shows no stand-in in its turn")

        // The press (a Cloud chat's Terminal, opened in the split): its target is read now.
        let pressed = store.daemonTargetReadNow(provisional.handle)

        // The split is made and settles while the Cloud machine is still making the terminal.
        store.noteSettledAtNextSnapshot(transaction)
        store.apply(snapshot: Self.splitMade(provisional))
        #expect(store.intentLog.entries.isEmpty, "the split did not settle")

        // Read only now, the stand-in traces to nothing: the old route's late read failed here.
        await #expect(throws: PendingPaneNotCreated.self) { _ = try await store.daemonTarget(provisional.handle) }
        // Read at the press, it names the daemon's pane, never the stand-in.
        #expect(try await pressed() == Self.daemonPane)
        #expect(store.mirrorViolations.isEmpty)
    }

    @Test func aStandInReadAtThePressWaitsForASplitStillInFlight() async throws {
        let store = Self.store()
        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitPane(pane: Self.pane, direction: .right, ratio: 0.5, provisional: provisional), transaction: transaction)
        let pressed = store.daemonTargetReadNow(provisional.handle)

        // The create sends before the split is made: it waits for the daemon's pane (no refusal, no stand-in sent).
        let send = Task { @MainActor in try await pressed() }
        for _ in 0..<5 { await Task.yield() }
        store.noteSettledAtNextSnapshot(transaction)
        store.apply(snapshot: Self.splitMade(provisional))
        #expect(try await send.value == Self.daemonPane)
    }

    @Test func aRefusedSplitIsNeverMadeAndADaemonPaneIsItself() async throws {
        let store = Self.store()
        #expect(try await store.daemonTargetReadNow(Self.pane)() == Self.pane)

        let provisional = ProvisionalPane()
        let transaction = ClientTransactionID.generate()
        store.intend(.splitPane(pane: Self.pane, direction: .right, ratio: 0.5, provisional: provisional), transaction: transaction)
        let pressed = store.daemonTargetReadNow(provisional.handle)
        store.rejectIntent(transaction)
        await #expect(throws: PendingPaneNotCreated.self) { _ = try await pressed() }
    }
}
