import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextSidebar
import Foundation
import Testing

/// The sidebar's mapping of the daemon-owned `_acpmux/here` summary (RFD 0140).
/// Unknown daemon states keep presence and edit counts while omitting the sync line.
struct SidebarHereStatusTests {
    private static func summary(
        _ sync: String,
        pendingEdits: UInt64 = 0,
        others: UInt32 = 0,
        agents: UInt32 = 0
    ) throws -> AcpmuxHere.Summary {
        let json = "\"sync\":\"\(sync)\",\"pendingEdits\":\(pendingEdits),\"others\":\(others),\"agents\":\(agents)"
        return try JSONDecoder().decode(AcpmuxHere.Summary.self, from: Data("{\(json)}".utf8))
    }

    @Test(arguments: [
        ("offline", SidebarLiveState.Status.Sync.offline),
        ("syncing", SidebarLiveState.Status.Sync.syncing),
        ("synced", SidebarLiveState.Status.Sync.synced),
        ("alone", SidebarLiveState.Status.Sync.alone),
    ])
    func mapsDaemonSyncStates(_ wire: String, _ expected: SidebarLiveState.Status.Sync) throws {
        let actual = SidebarHereStatus.status(try Self.summary(wire, pendingEdits: 7, others: 2, agents: 3))
        #expect(actual?.sync == expected)
        #expect(actual?.pendingEdits == 7)
        #expect(actual?.others == 2)
        #expect(actual?.agents == 3)
    }

    @Test func unknownDaemonStateOmitsSyncLineAndPreservesCounts() throws {
        let actual = SidebarHereStatus.status(try Self.summary("future-state", pendingEdits: 11, others: 4, agents: 5))
        #expect(actual == SidebarLiveState.Status(sync: nil, pendingEdits: 11, others: 4, agents: 5))
    }

    @Test func missingSummaryIsUnavailable() {
        #expect(SidebarHereStatus.status(nil) == nil)
    }
}
