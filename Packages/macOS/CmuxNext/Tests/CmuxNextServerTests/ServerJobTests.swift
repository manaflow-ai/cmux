@testable import CmuxNextServer
import Dispatch
import Foundation
import os
import ServiceManagement
import Testing

/// The server's launchd jobs. macOS answers for them through a service that can be stuck: the app then says so.
@MainActor @Suite(.timeLimit(.minutes(1))) struct ServerJobTests {
    /// macOS's side of one job; while `stuck`, no call returns until the test lets it.
    nonisolated final class Mac: Sendable {
        private struct State { var status: SMAppService.Status; var stuck: Bool; var calls: [String] = []; var onMain = false }
        private let state: OSAllocatedUnfairLock<State>
        private let answers = DispatchSemaphore(value: 0)
        init(_ status: SMAppService.Status, stuck: Bool = false) {
            state = OSAllocatedUnfairLock(initialState: State(status: status, stuck: stuck))
        }

        var calls: [String] { state.withLock { $0.calls } }
        var askedOnMain: Bool { state.withLock { $0.onMain } }
        func letItAnswer() { answers.signal() }

        private func take(_ call: String, then status: SMAppService.Status? = nil) -> SMAppService.Status {
            let onMain = Thread.isMainThread
            let stuck = state.withLock { $0.calls.append(call); $0.onMain = $0.onMain || onMain; return $0.stuck }
            // Bounded, so a click that waits for it fails the test instead of hanging the test run.
            if stuck { _ = answers.wait(timeout: .now() + 5) }
            return state.withLock { if let status { $0.status = status }; return $0.status }
        }

        func job(limit: Duration = .seconds(10)) -> ServerJob {
            ServerJob(service: .init(status: { self.take("status") }, register: { _ = self.take("register", then: .enabled) },
                                     unregister: { _ = self.take("unregister", then: .notRegistered) }), openLoginItems: {}, limit: limit)
        }
    }

    @Test func aStuckMacSaysSoInsteadOfHoldingTheApp() async {
        let mac = Mac(.notRegistered, stuck: true)
        defer { mac.letItAnswer() }
        let job = mac.job(limit: .milliseconds(20))
        await #expect(throws: ServerJob.Failure.noAnswer) { try await job.register() }
        #expect(!mac.askedOnMain, "the main thread must never wait for macOS's login item service")
        #expect(mac.calls == ["status"], "nothing is registered without an answer")
    }

    @Test func registeringTwiceRegistersOnce() async throws {
        let mac = Mac(.notRegistered), job = mac.job()
        try await job.register()
        try await job.register()
        #expect(mac.calls == ["status", "register", "status", "status"])
    }

    @Test func aBlockedJobAsksForApproval() async {
        let job = Mac(.requiresApproval).job()
        await #expect(throws: ServerJob.Failure.requiresApproval) { try await job.register() }
    }

    @Test func unregisteringSkipsAJobThatIsNotThere() async throws {
        let absent = Mac(.notRegistered), present = Mac(.enabled)
        try await absent.job().unregister()
        try await present.job().unregister()
        #expect(absent.calls == ["status"])
        #expect(present.calls == ["status", "unregister"])
    }
}
