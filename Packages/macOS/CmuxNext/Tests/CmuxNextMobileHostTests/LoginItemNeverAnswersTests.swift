import CmuxNextCompat
import CmuxNextMobile
@testable import CmuxNextMobileHost
import Dispatch
import Foundation
import ServiceManagement
import Testing

/// macOS answers for a login item through a daemon of its own (`smd`). While that daemon is stuck the question never
/// returns, and asked on the main thread at launch it left cmux open with an empty first window for good.
@MainActor @Suite(.timeLimit(.minutes(1))) struct LoginItemNeverAnswersTests {
    /// A Mac whose login item service does not answer until the test lets it.
    nonisolated final class StuckMac: Sendable {
        private let answers = DispatchSemaphore(value: 0)
        private let seen = Mutex<(asked: Bool, onMain: Bool, returned: Bool)>((false, false, false))

        var asked: Bool { seen.withLock { $0.asked } }
        var askedOnMain: Bool { seen.withLock { $0.onMain } }
        var returned: Bool { seen.withLock { $0.returned } }

        func status() -> SMAppService.Status {
            seen.withLock { $0.asked = true; $0.onMain = $0.onMain || Thread.isMainThread }
            // Bounded, so a launch that waits for it fails this test instead of hanging the test run.
            _ = answers.wait(timeout: .now() + 10)
            seen.withLock { $0.returned = true }
            return .notRegistered
        }

        func letItAnswer() { answers.signal() }
    }

    @Test(arguments: [false, true])
    func theLaunchGoesOnWhileMacOSDoesNotAnswer(startFromPhone: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mac = StuckMac()
        defer { mac.letItAnswer() }
        let agent = MobileStandbyAgent(isBundled: { true }, service: .init(status: { mac.status() }, register: {}, unregister: {}))
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        host.dependencies = .init(executable: nil, baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test",
                                  buildSpace: .nightly, stateDirectory: directory, accessToken: { _ in throw CancellationError() },
                                  daemonSocket: { throw CancellationError() }, acpmux: { nil }, fileRoots: { [] },
                                  computerName: { "Mac" },
                                  standby: .init(directory: directory.appendingPathComponent("standby"), agent: agent))
        host.setKeepAwake = { _ in }
        defer { host.stop() }
        host.follow(allowed: { true })
        host.standby.follow({ startFromPhone }, host: host)
        host.accountChanged(.init(userID: "user", teamID: "team", teamName: nil, email: "me@example.com"))
        while !(host.standby.applies == startFromPhone && mac.asked) {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(!mac.askedOnMain, "the main thread must never wait for macOS's login item service")
        #expect(!mac.returned, "the main thread went on while macOS had not answered")
    }
}
