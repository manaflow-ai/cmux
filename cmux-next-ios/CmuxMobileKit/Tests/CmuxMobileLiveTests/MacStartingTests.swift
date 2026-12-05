#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The before proof of T16 (the cold Mac app), on the base without the fix: the Mac's host holds the list's
/// channel while cmux on the Mac starts and says `mac-starting`; the phone ignores it and fails the list at
/// its 10 s deadline. Expected to FAIL here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct MacStartingTests {
    @Test func aMacThatSaysItIsStartingIsWaitedForPastTheListsDeadline() async throws {
        let base = WorkspacesChannelLostTests()
        let rig = try await base.rig()
        defer { rig.stop() }
        let link = try #require(rig.session.servedLink)
        rig.dialer.startsDaemon = true
        rig.dialer.closeDaemonChannels()
        try await base.nextTry(rig, in: .milliseconds(250), "its first try")
        try await base.eventually("the held channel's setup") {
            rig.dialer.channels(on: link).count >= 2 && (rig.dialer.channels(on: link).last?.bytesSent ?? 0) > 0
        }
        try await base.letWokenTasksRun()
        let channel = try #require(rig.dialer.channels(on: link).last)
        rig.clock.advance(by: WorkspacesChannelLostTests.deadline + .seconds(5))
        try await base.letWokenTasksRun()
        #expect(!channel.closedByPhone, "the phone gave up on a Mac that said it was starting")
        #expect(rig.session.workspacesRebind?.attempt?.isCancelled == false)
    }
}
#endif
