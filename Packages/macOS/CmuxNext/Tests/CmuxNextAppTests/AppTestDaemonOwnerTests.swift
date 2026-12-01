@testable import CmuxNextAgentPane
@testable import CmuxNextDaemon
import Darwin
import Foundation
import Testing

@Suite(.serialized)
struct AppTestDaemonOwnerTests {
    private struct HandshakeFailed: Error {}

    @Test func aFailedHandshakeStillStopsTheRecordedProcess() async throws {
        try await withChild { endpoint, identity in
            let exited = await AppTestDaemonOwner.reap(endpoint, process: identity, grace: .seconds(1)) {
                throw HandshakeFailed()
            }
            #expect(exited)
        }
    }

    @Test func anUnreadableIdentityDoesNotClaimAStillRunningDaemonExited() async throws {
        try await withChild { endpoint, identity in
            let exited = await AppTestDaemonOwner.waitForRecordedExit(pid: identity.pid, process: identity,
                                                                       timeout: .milliseconds(50), currentProcess: { _ in nil })
            #expect(!exited, "an unreadable identity must keep waiting")
        }
    }

}
