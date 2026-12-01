@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
@testable import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

/// What the sidebar pass derives per machine and per row is derived once per input change, not once per pass
/// (RFD 0226: a derived value is answered from a cache its input's change invalidates). Leo's NIGHTLY
/// 4657674409601 (2026-12-01) stalled 76-99 ms in `MachineRegistry.compatibility(of:)` per pass, 51 ms in
/// `SidebarLayout.parentTitles` per layout, and 63-70 ms in `SidebarDocSections.sections` filtering every
/// machine's items once per machine.
@MainActor
struct SidebarPassDerivedOnceTests {
    static func identity(_ capabilities: [String], session: String = "cmux-remote-abcd1234") throws -> DaemonIdentity {
        let list = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        let json = #"{"app":"cmux-tui","protocol":1,"session":""# + session + #"","generation":"g1","capabilities":["# + list + "]}"
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    static func remote() throws -> (ServerMachineSession, MachineRegistry) {
        let machines = MachineRegistry(local: DaemonService())
        let reach = try ServerReach(hostID: "host_passonce01", installID: "inst_passonce02", name: "Mini",
                                    route: .overlay(linkSocket: "/private/tmp/cn-pass-once.sock"))
        let session = ServerMachineSession(reach: reach, binary: nil,
                                           paths: .init(root: URL(fileURLWithPath: "/private/tmp/cn-pass-once-unused")),
                                           environment: { [:] }, localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        let identity = try identity(DaemonCapability.required)
        session.daemon.store.noteHandshake(identity)
        session.daemon.store.connectionState = .connected(identity)
        machines.add(session)
        return (session, machines)
    }

    /// Fails if `compatibility(of:)` derives per call: 200 sidebar passes over one machine derive it once.
    @Test func compatibilityIsDerivedOncePerHandshake() throws {
        let (session, machines) = try Self.remote()
        let daemon = session.daemon
        let first = machines.compatibility(of: daemon)
        #expect(first?.level == .limited, "the fixture serves the required capabilities only")
        for _ in 0..<200 { _ = machines.compatibility(of: daemon) }
        _ = session.sidebarMachine(machines: machines)
        #expect(daemon.compatibilityDerivations == 1, "derived once, then read from the memo")

        // A new handshake (an upgraded daemon) is the delta that derives it again, with the new capabilities.
        daemon.store.noteHandshake(try Self.identity(DaemonCapability.required + DaemonCapability.optional))
        #expect(machines.compatibility(of: daemon)?.level == .current)
        for _ in 0..<200 { _ = machines.compatibility(of: daemon) }
        #expect(daemon.compatibilityDerivations == 2)
    }

    /// The parent titles are answered from the row index and kept while the rows and the tree are unchanged; a
    /// renamed parent's new title shows.
    @Test func parentTitlesFollowTheRowsWithoutAWalkPerLayout() {
        let parent = SidebarWorkspace(id: WorkspaceID("p"), title: "coord")
        let child = SidebarWorkspace(id: WorkspaceID("c"), title: "coord")
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)),
                                                           nodes: [.workspace(parent), .workspace(child)])])
        let parents = [child.id: parent.id]
        #expect(model.parentTitles(parents) == [child.id: "coord"])
        let revision = model.parentTitlesCache?.revision
        #expect(model.parentTitles(parents) == [child.id: "coord"])
        #expect(model.parentTitlesCache?.revision == revision)
        #expect(model.parentTitles([child.id: WorkspaceID("gone")]).isEmpty, "a parent outside the list gives no title")
        var renamed = parent
        renamed.title = "lead"
        _ = model.patchWorkspaces([renamed])
        #expect(model.parentTitles(parents) == [child.id: "lead"])
        #expect(model.parentTitles([:]).isEmpty)
    }

    /// The placed set of each session is made with the projection, and follows an edit of its items.
    @Test func projectionIndexesPlacedWorkspacesBySession() {
        let a = SidebarDocWorkspaceRef(sessionID: "s1", workspaceID: "w1")
        let b = SidebarDocWorkspaceRef(sessionID: "s2", workspaceID: "w2")
        var placed = SidebarDocProjection.placedBySession([a: "i1", b: "i2"])
        #expect(placed == ["s1": ["w1"], "s2": ["w2"]])
        placed = SidebarDocProjection.placedBySession([:])
        #expect(placed.isEmpty)
    }
}
