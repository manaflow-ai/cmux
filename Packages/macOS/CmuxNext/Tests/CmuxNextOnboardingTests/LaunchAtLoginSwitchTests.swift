@testable import CmuxNextOnboarding
import Dispatch
import Foundation
import os
import Testing

/// Setup's "open at login" switch. macOS answers for login items through a service that can be stuck: the click must
/// never wait for it.
@MainActor @Suite(.timeLimit(.minutes(1))) struct LaunchAtLoginSwitchTests {
    /// A Mac's login item; while `stuck`, no call returns until the test lets it.
    nonisolated final class Mac: Sendable {
        private struct State { var calls: [String] = []; var onMain = false; var returned = false; var stuck = false }
        private let state: OSAllocatedUnfairLock<State>
        private let answers = DispatchSemaphore(value: 0)
        init(stuck: Bool = false) { state = OSAllocatedUnfairLock(initialState: State(stuck: stuck)) }

        var calls: [String] { state.withLock { $0.calls } }
        var askedOnMain: Bool { state.withLock { $0.onMain } }
        var returned: Bool { state.withLock { $0.returned } }
        func letItAnswer() { state.withLock { $0.stuck = false }; answers.signal() }

        private func take(_ call: String) {
            let onMain = Thread.isMainThread
            let stuck = state.withLock { $0.calls.append(call); $0.onMain = $0.onMain || onMain; return $0.stuck }
            // Bounded, so a click that waits for it fails the test instead of hanging the test run.
            if stuck { _ = answers.wait(timeout: .now() + 10) }
            state.withLock { $0.returned = true }
        }

        func service(enabled: Bool = false) -> LaunchAtLoginSwitch.Service {
            .init(isEnabled: { self.take("status"); return enabled }, register: { self.take("register") }, unregister: { self.take("unregister") })
        }
    }

    static func until(_ condition: @MainActor () -> Bool) async throws {
        while !condition() {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    @Test func theClickNeverWaitsForMacOS() async throws {
        let mac = Mac(stuck: true)
        defer { mac.letItAnswer() }
        let login = LaunchAtLoginSwitch(service: mac.service())
        login.toggle()
        #expect(login.isOn, "the switch moves at once")
        try await Self.until { !mac.calls.isEmpty }
        #expect(!mac.askedOnMain, "the main thread must never wait for macOS's login item service")
        #expect(!mac.returned, "the click was done while macOS had not answered")
    }

    @Test func withoutAnAnswerTheSwitchGoesBack() async throws {
        let mac = Mac(stuck: true)
        defer { mac.letItAnswer() }
        let login = LaunchAtLoginSwitch(service: mac.service(), limit: .milliseconds(20))
        login.toggle()
        try await Self.until { login.isSettled }
        #expect(!login.isOn, "macOS did not take the choice")
        #expect(mac.calls == ["register"])
    }

    @Test func aChoiceMadeWhileTheStatusIsReadWins() async throws {
        let mac = Mac()
        let login = LaunchAtLoginSwitch(service: mac.service(enabled: false))
        login.read()
        login.toggle()
        try await Self.until { login.isSettled }
        #expect(login.isOn)
        #expect(mac.calls == ["status", "register"])
    }

    @Test func theStatusShowsAndTurningItOffRemovesIt() async throws {
        let mac = Mac()
        let login = LaunchAtLoginSwitch(service: mac.service(enabled: true))
        login.read()
        try await Self.until { login.isSettled }
        #expect(login.isOn)
        login.toggle()
        try await Self.until { login.isSettled }
        #expect(!login.isOn)
        #expect(mac.calls == ["status", "unregister"])
    }
}
