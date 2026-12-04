import CmuxNextCompat
import CmuxNextMobile
@testable import CmuxNextMobileHost
import CmuxNextWakeupsTestSupport
import Foundation
import Observation
import Synchronization
import Testing

/// I29: the iPhone host follows the account. Signed out, it stops (and shows why); signed in again, it starts again,
/// so phones see the Mac come back without a relaunch. A session that ended on its own signs off first.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneHostAccountReconcileTests {
    @Observable @MainActor final class Toggle {
        var on = true
    }

    /// Each start reaches the identity read (the step right before hostd); this suite starts no hostd, so it stops there.
    nonisolated final class Starts: Sendable {
        private let count = Mutex(0)
        var started: Int { count.withLock { $0 } }
        func read() throws -> MobileHostMacIdentity {
            count.withLock { $0 += 1 }
            throw CancellationError()
        }
    }

    static func host(starts: Starts, directory: URL) -> IPhoneHostService {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        host.identityRetryClock = ManualClock()
        host.dependencies = .init(executable: URL(fileURLWithPath: "/nonexistent/cmux-mobile-host"),
                                  baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test", buildSpace: .nightly,
                                  stateDirectory: directory, accessToken: { _ in throw CancellationError() },
                                  daemonSocket: { "/nonexistent/daemon.sock" }, acpmux: { nil }, fileRoots: { [] },
                                  computerName: { "Mac" }, macIdentity: { _ in try starts.read() })
        return host
    }

    static let account = IPhoneHostService.Account(userID: "user", teamID: "team", teamName: nil, email: nil)

    static func until(_ condition: @MainActor () -> Bool) async {
        while !condition() { await Task.yield() }
    }

    @Test func noAccountStopsTheHostAndAnAccountStartsItAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let starts = Starts(), toggle = Toggle()
        let host = Self.host(starts: starts, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { toggle.on })

        host.accountChanged(Self.account)
        await Self.until { starts.started == 1 }

        host.accountChanged(nil)
        await Self.until { host.phase == .unavailable(IPhoneHostStrings.signedOut) }
        #expect(starts.started == 1)

        host.accountChanged(Self.account)
        await Self.until { starts.started == 2 }
        #expect(host.phase != .unavailable(IPhoneHostStrings.signedOut))
    }

    /// Only an account that went away on its own signs off: not turning connections off, not the person's own
    /// sign-out, and not a host that was not running.
    @Test func onlyASessionThatEndedOnItsOwnSignsOff() {
        #expect(IPhoneHostService.signsOff(wasRunning: true, allowed: true, signedIn: false, sessionEnded: { true }))
        #expect(!IPhoneHostService.signsOff(wasRunning: true, allowed: true, signedIn: false, sessionEnded: { false }))
        #expect(!IPhoneHostService.signsOff(wasRunning: true, allowed: false, signedIn: true, sessionEnded: { true }))
        #expect(!IPhoneHostService.signsOff(wasRunning: true, allowed: true, signedIn: true, sessionEnded: { true }))
        #expect(!IPhoneHostService.signsOff(wasRunning: false, allowed: true, signedIn: false, sessionEnded: { true }))
    }
}
