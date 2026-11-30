@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextCompat
import Foundation
import Testing

/// Under `CMUX_CLOUD_LAZY_CARRIERS=1` (Rust: cmux-cloud-start-core `lazy_carriers`) a listed Cloud machine runs no carrier serve and dials nothing until its first use:
/// 200 listed live machines start 0 connects, not 200; an attach (opening it) connects the one used.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct CloudLazyCarrierTests {
    static func listed(_ id: String, waiting: Bool) -> CloudMachineSession {
        let session = CloudMachineSession(machine: CloudMachine(id: id, status: .paused, displayName: "Lazy VM"),
                                          appLink: CloudLinkSession(key: CloudLinkKey(machine: id),
                                                                    resolver: LazyDownResolver()),
                                          localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        session.waitsForFirstUse = waiting
        return session
    }

    /// The count the PR body reports: connects started by 200 listed machines whose records turn running.
    static func connectsAtList(waiting: Bool) -> Int {
        let sessions = (0..<200).map { listed("vm-lazy-\($0)-\(UUID().uuidString.prefix(6))", waiting: waiting) }
        defer { sessions.forEach { $0.disconnect() } }
        for session in sessions {
            var running = session.machine
            running.status = .running
            session.applyRecord(running)
        }
        return sessions.reduce(0) { $0 + $1.connects }
    }

    @Test func listedMachinesConnectOnlyOnFirstUse() {
        #expect(Self.connectsAtList(waiting: false) == 200, "eager: every listed machine that runs connects")
        #expect(Self.connectsAtList(waiting: true) == 0, "lazy: none connects until used")
    }

    @Test func anAttachEndsTheWaitAndConnects() {
        let session = Self.listed("vm-lazy-use-\(UUID().uuidString.prefix(6))", waiting: true)
        defer { session.disconnect() }
        var running = session.machine
        running.status = .running
        session.applyRecord(running)
        #expect(session.connects == 0)
        session.attach(origin: .user)
        #expect(!session.waitsForFirstUse)
        #expect(session.connects == 1, "the machine used connects")
    }
}

/// A `cloud.machine.connect` that reports the link down: the tests count connects, not links.
private struct LazyDownResolver: CloudLinkResolver {
    func open(_ key: CloudLinkKey, intent: String, origin: CloudLinkOrigin) async throws -> CloudLinkSocket {
        throw CloudLinkError.disconnected(reason: "link down")
    }

    func close(_ key: CloudLinkKey) async {}
}
