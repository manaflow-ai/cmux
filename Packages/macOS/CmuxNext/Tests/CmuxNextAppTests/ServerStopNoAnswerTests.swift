@testable import CmuxNextApp
@testable import CmuxNextServer
import Dispatch
import Foundation
import Testing

/// Stop Serving on a Mac whose login item service does not answer: one clear sentence, and nothing claimed.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ServerStopNoAnswerTests {
    @Test func stopServingSaysToRestartTheMac() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let answers = DispatchSemaphore(value: 0)
        defer { answers.signal() }
        let helper = ServerJob(service: .init(status: { answers.wait(); return .notRegistered }, register: {}, unregister: {}),
                               openLoginItems: {}, limit: .milliseconds(20))
        let stop = ServerStopServing(agent: nil, helper: helper, revert: { _ in }, gate: ServerFixGate(),
                                     ledger: ServerFixLedger(url: directory.appendingPathComponent("ledger.json")))
        await #expect(throws: ServerStopServing.Failure.job(.noAnswer)) { try await stop.run() }
        #expect(ServerStopServing.Failure.job(.noAnswer).message == ServerHealthFixer.reject(for: .job(.noAnswer)))
    }
}
