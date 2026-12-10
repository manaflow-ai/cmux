import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Cmd-N's row shows in the turn of the press, also while the window's rows are a projection behind the sidebar
/// document and do not list the window's current row yet (`NewWorkspaceDefaultSlot.awaitsCurrentAnchor`). The stand-in
/// used to be left out until the window's next rows pass, which is paced (`SidebarSameTurn.Pacing`: at least a frame,
/// and as long as the pass cost at large sessions). The window runs that pass in the press's turn instead, so the row
/// draws at once, at the slot the caught-up rows give it.
@MainActor @Suite(.serialized) struct CmdNStandInDrawsInPressTurnTests {
    @Test func aStandInWaitingForItsCurrentRowDrawsInThePressTurn() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let identity = try PlacementStaleRowsTests.identity(mixedOrder: false)
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: PlacementStaleRowsTests.tree(["k1", "k2"], personal: ["k1", "k2"]))
        let windows = services.windows
        windows.ordersWindowsIn = false
        let controller = try #require(windows.openWindow(workspaces: ["k2"]))
        defer { controller.teardown(); controller.window?.close() }
        controller.sidebar.resync()
        let machine = try #require(services.machines.daemon(forWorkspace: "k1")?.machineID)
        let model = controller.sidebar.model
        try #require(model.lists(SidebarWorkspaceID("k2")), "SETUP: the window does not list its own workspace")
        try await ColdCmdNWindowRowsTests.withDocument(shown: true, services: services) { _ in
            // The window's rows were built before this projection: they are a projection behind, and k1 (the current
            // row the setting places after) is not among them.
            try #require(controller.sidebar.rows.layoutCatchingUp, "SETUP: the window's rows are not behind the document")
            try #require(!model.lists(SidebarWorkspaceID("k1")), "SETUP: the window lists the current row already")
            let rows = PendingWorkspaceRows.shared
            defer { rows.remove("probe") }
            rows.add(creating: "probe", window: controller.state.id, machine: CmuxNextSidebar.MachineID(machine), name: "probe",
                     opensPage: true, slot: nil, byDefault: NewWorkspaceDefaultSlot(placement: .afterCurrent, current: "k1", currentMachine: machine))
            #expect(model.lists(SidebarWorkspaceID("probe")), "Cmd-N's row waited for a later rows pass: \(model.sections.flatMap(\.workspaces).map(\.id.rawValue))")
            #expect(model.lists(SidebarWorkspaceID("k2")), "the press's rows pass lost the window's own row")
        }
    }
}
