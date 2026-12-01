@testable import CmuxNextApp
import CmuxNextAccount
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation
import Testing

/// Leo, 2026-11-29: "damn weren't we migrating more shit off the main thread we'd better keep hill climbing that as well as just
/// generally finding more efficiency wins where we can fundamentally". A session keeps its record's facts (one Rust round trip a
/// record, not one a read); `allows` answers as the record's own rules do, follows a new record, and still wakes its observers.
@MainActor @Suite struct CloudMachineSessionFactsTests {
    private struct NoLinkResolver: CloudLinkResolver {
        func open(_ key: CloudLinkKey, intent: String, origin: CloudLinkOrigin) async throws -> CloudLinkSocket {
            throw CloudLinkError.disconnected(reason: "test")
        }

        func close(_ key: CloudLinkKey) async {}
    }

    private nonisolated final class Flag: Sendable { let value = Mutex(false) }

    @Test func allowsFollowsTheRecordAndWakesItsObservers() {
        let id = "vm-facts-\(UUID().uuidString.prefix(8))"
        let session = CloudMachineSession(machine: CloudMachine(id: id, status: .running, displayName: "Facts"),
                                          appLink: CloudLinkSession(key: CloudLinkKey(machine: id), resolver: NoLinkResolver()),
                                          localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        for operation in CloudMachine.Capabilities.Operation.allCases {
            #expect(session.allows(operation) == session.machine.allows(operation), "\(operation) on the first record")
        }
        let woke = Flag()
        _ = withObservationTracking { session.allows(.exec) } onChange: { woke.value.withLock { $0 = true } }
        session.machine.status = .destroyed
        #expect(woke.value.withLock { $0 }, "a reader of allows wakes when the record changes")
        for operation in CloudMachine.Capabilities.Operation.allCases {
            #expect(session.allows(operation) == session.machine.allows(operation), "\(operation) after the record changed")
        }
    }
}
