@testable import CmuxNextApp
import CmuxNextDaemonService
import Foundation
import Testing

/// Cloud v1 is off (Cloud is cloud-ts, 2026-12-04): a chat makes and wakes no v1 machine. `cloud.startChat`, Move to
/// Cloud, Start Cloud Session and the typing prewarm ask this guard before they reach `createMachine` or
/// `resumeMachine`.
@Suite
@MainActor
struct CloudV1OffTests {
    @Test func aChatsMachineIsRefusedWhileV1IsOff() {
        #expect(throws: ActionFailure.self) { try CloudService.refuseV1Chat(off: true) }
    }

    /// `cloud.newWorkspacesInCloud` sends no New Workspace to the first Cloud while v1 is off.
    @Test func newWorkspacesStayOnThisMacWhileV1IsOff() {
        #expect(!CloudService.newWorkspacesGoToCloud(true, off: true))
        #expect(CloudService.newWorkspacesGoToCloud(true, off: false))
        #expect(!CloudService.newWorkspacesGoToCloud(false, off: false))
        // The kept flow's tests still run it: the guard is off in a test process.
        #expect(CloudService.newWorkspacesGoToCloud(true))
    }

    /// The tests of the kept create and move run them: the guard is off in a test process.
    @Test func theGuardIsOffInATestProcess() throws {
        #expect(!CloudService.cloudV1Off)
        try CloudService.refuseV1Chat()
        try CloudService.refuseV1Chat(off: false)
    }
}
