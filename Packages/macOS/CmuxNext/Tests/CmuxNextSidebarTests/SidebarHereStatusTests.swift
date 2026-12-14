@testable import CmuxNextSidebar
import Testing

@MainActor struct SidebarHereStatusTests {
    @Test(arguments: [
        ("offline", SidebarLiveState.Status.Sync.offline),
        ("syncing", SidebarLiveState.Status.Sync.syncing),
        ("synced", SidebarLiveState.Status.Sync.synced),
        ("alone", SidebarLiveState.Status.Sync.alone),
    ])
    func mapsDaemonSyncStates(_ wire: String, _ expected: SidebarLiveState.Status.Sync) {
        #expect(SidebarLiveState.Status.Sync(rawValue: wire) == expected)
    }

    @Test func unknownPhasePreservesPresenceWithoutClaimingOffline() {
        let status = SidebarLiveState.Status(phase: .init(rawValue: "future-state"), pendingEdits: 11, others: 4, agents: 5)
        #expect(status.phase == nil)
        #expect(Strings.liveStatus(status).count == 2)
        #expect(Strings.liveStatus(nil).isEmpty)
    }

    @Test func coalescesReadsKeepsLastValueOnFailureAndClearsItOnLegacyReply() async {
        enum Failure: Error { case timeout }
        var count = 0
        let snapshot = SidebarLiveState.Status(phase: .offline, pendingEdits: 7, others: 2, agents: 3)
        let reader = SidebarHereStatus {
            count += 1
            if count == 1 { return snapshot }
            if count == 2 { throw Failure.timeout }
            return nil
        }
        #expect(reader.value == nil)
        let first = reader.refresh()
        let second = reader.refresh()
        await first.value
        await second.value
        #expect(count == 1)
        #expect(reader.value == snapshot)
        await reader.refresh().value
        #expect(reader.value == snapshot)
        await reader.refresh().value
        #expect(count == 3)
        #expect(reader.value == nil)
    }
}
