@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// cmux's own code without the hardened runtime (a DEV build's) is its own only when cmux itself starts it from inside
/// the bundle cmux runs from. dyld takes `DYLD_INSERT_LIBRARIES` for such code with every file intact, so a process
/// that already runs says nothing, by its signature or its files, about what runs in it. It was once own wherever it
/// ran: any running copy of a DEV build's code was shown with no card, and got the person's typing. One reached by its
/// socket, or a copy at another path, now gets the card as any other code does.
///
/// The app is ``ReproApp``'s `plain` one: the same app signed without the hardened runtime.
@Suite(.serialized)
nonisolated struct RemoteLayerOwnCodeUnhardenedTests {
    @Test func aRunningCopyWithoutTheHardenedRuntimeIsOwnOnlyWhenCmuxStartsIt() async throws {
        let app = try ReproApp.make()
        let own = RemoteLayerOwnCode(app: [try RemoteLayerCode.file(app.plain).get().signer])
        let running = try await app.start(app.plain)
        defer { running.stop() }
        let atHome = try RemoteLayerOwnCodeFilesTests.listener(running.socket)
        #expect(!atHome.hardenedRuntime)
        #expect(own.isThisApp(atHome))
        // Reached running, from the very bundle cmux runs from: code like any other.
        #expect(!own.owns(atHome))
        // The same process as one cmux started itself, and the file cmux would start: its own.
        #expect(own.owns(atHome, launched: true))
        #expect(own.owns(try RemoteLayerCode.file(app.plain).get(), launched: true))
        #expect(!own.owns(try RemoteLayerCode.file(app.plain).get()))

        // A copy at another path is not, started by cmux or not.
        let copy = try app.copy(app.plain, to: "elsewhere-unhardened")
        let elsewhere = try await app.start(copy)
        defer { elsewhere.stop() }
        let atCopy = try RemoteLayerOwnCodeFilesTests.listener(elsewhere.socket)
        #expect(own.isThisApp(atCopy))
        #expect(!own.owns(atCopy))
        #expect(!own.owns(atCopy, launched: true))
        #expect(!own.owns(try RemoteLayerCode.file(copy).get(), launched: true))
    }

    /// The attach asks the person about it (refused here, where no one is asked, as code they have not added), and the
    /// check `remoteLayer.open` makes of the socket says the same: not cmux's own, not added. Once they add it, it is
    /// shown as an added helper whose code is not sealed is: on their word for each start.
    @MainActor @Test func attachingARunningCopyWithoutTheHardenedRuntimeAsksThePerson() async throws {
        let app = try ReproApp.make()
        let own = RemoteLayerOwnCode(app: [try RemoteLayerCode.file(app.plain).get().signer])
        let running = try await app.start(app.plain)
        defer { running.stop() }
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals, ownCode: own)
        do {
            let handle = try await launcher.start(.attach(socket: running.socket))
            Darwin.close(handle.fd)
            Issue.record("a running copy without the hardened runtime was shown with no card")
        } catch let refused as RemoteLayerHelperLauncher.Failure {
            guard case .notAdded = refused else {
                Issue.record("refused as \(refused), not as code the person has not added")
                return
            }
        }
        let check = await RemoteLayerPanes(approvals: approvals, ownCode: own).check(socket: running.socket)
        #expect(!check.own)
        #expect(!check.isAdded)
    }

    /// A cmux shown in a pane still takes its own app's code as the cmux that shows it, with the hardened runtime or
    /// without: it has no card to ask on.
    @Test func anEmbeddedCmuxWithoutTheHardenedRuntimeStillTakesItsOwnApp() async throws {
        let app = try ReproApp.make()
        let own = RemoteLayerOwnCode(app: [try RemoteLayerCode.file(app.plain).get().signer])
        let running = try await app.start(app.plain)
        defer { running.stop() }
        #expect(own.admitsHost(try RemoteLayerOwnCodeFilesTests.listener(running.socket)))
    }
}
