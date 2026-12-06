@testable import CmuxNextApp
@testable import CmuxNextDaemonService
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextServer
import CmuxNextWakeups
import Foundation
import Testing

/// lifecycle-flows-audit part 3: a Forget the home daemon did not take (no home daemon, a failed
/// `forget-session`, a failed saved-list write) used to show the machine as forgotten and bring it
/// back at the next launch with no word. Now the machine comes back at once, its peer stays, and
/// the caller says so (the toast in `RemoteForgetUndo`, an `ActionWorkFailure` for automation).
@MainActor @Suite(.serialized) struct ForgetFailureKeepsMachineTests {
    static func service() -> SSHService {
        SSHService(machines: MachineRegistry(local: DaemonService()), bundleID: nil, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
    }

    @Test func aFailedWriteBringsTheMachineBackAndKeepsThePeer() async throws {
        let ssh = Self.service()
        let session = try ForgetRemovesBothListsTests.session("leo@studio.example.ts.net")
        ssh.machines.add(session)
        var removedPeers = 0
        ssh.peerForgets.remove = { matches in removedPeers += ["leo@studio.example.ts.net"].filter(matches).count }
        var writes = 0
        ssh.forgetWrites = { _ in writes += 1; return false }

        let forgot = await ssh.forget(session)

        #expect(!forgot, "the caller learns the Forget did not land")
        #expect(writes == 1)
        #expect(!ssh.forgotten.contains(session.machineID), "undone: the machine is restored to the list, not shown as forgotten")
        #expect(removedPeers == 0, "nothing after the failed write runs: the peer stays")
    }

    @Test func noHomeDaemonIsAFailedForget() async throws {
        let ssh = Self.service() // its DaemonService never started: no connection, nothing to wait for
        let session = try ForgetRemovesBothListsTests.session("leo@gpu-west.example.ts.net")
        ssh.machines.add(session)
        var removedPeers = 0
        ssh.peerForgets.remove = { _ in removedPeers += 1 }

        let pending = ssh.hide(session)
        #expect(await !ssh.commitForget(pending), "no home daemon took it, so it is not written")
        #expect(removedPeers == 0)
        #expect(ssh.forgotten.contains(session.machineID), "the caller (toast or forget) decides to bring it back")
    }

    @Test func aWrittenForgetStaysForgotten() async throws {
        let ssh = Self.service()
        let session = try ForgetRemovesBothListsTests.session("leo@studio.example.ts.net")
        ssh.machines.add(session)
        ssh.peerForgets.remove = { _ in }
        ssh.forgetWrites = { _ in true }

        #expect(await ssh.forget(session))
        #expect(ssh.forgotten.contains(session.machineID))
        #expect(ssh.machines.sshSession(session.machineID) == nil)
    }

    @Test func anUndoneForgetWritesNothingAndIsNoFailure() async throws {
        let ssh = Self.service()
        let session = try ForgetRemovesBothListsTests.session("leo@studio.example.ts.net")
        ssh.machines.add(session)
        var writes = 0
        ssh.forgetWrites = { _ in writes += 1; return false }

        let pending = ssh.hide(session)
        ssh.unhide(pending)
        #expect(await ssh.commitForget(pending), "Undo: nothing to write, so no error toast")
        #expect(writes == 0)
    }

    @Test func theFailureNoticeNamesTheMachine() {
        #expect(RemoteStrings.forgetFailed("studio").contains("studio"))
    }
}
