import CmuxNextCompat
import CmuxNextMobile
import CmuxNextSettings
@testable import CmuxNextMobileHost
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Dispatch
import Foundation
import Observation
import ServiceManagement
import Synchronization
import Testing

/// Starting cmux from a phone (`mobile.startFromPhone`, on by default since T45; cmux-next-ios PROTOCOL.md and
/// SECURITY.md "Starting cmux from a phone") and `phone.keepAwakeWhileConnected`, the Mac app's half: the
/// login item follows the setting only while iPhone connections are on for a signed-in account, Settings
/// says where it stands and what sleep means, and a linked phone holds the Mac awake for two more minutes.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneStartFromPhoneTests {
    @Observable @MainActor final class Switches {
        var allowed = true
        var startFromPhone = false
    }

    /// The SMAppService calls the agent made (off the main thread), and the status it reports.
    nonisolated final class Login: Sendable {
        struct Refused: Error {}
        private struct State {
            var status: SMAppService.Status = .notRegistered
            var calls: [String] = []
            var registerStatus: SMAppService.Status = .enabled
            var failures = 0
        }
        private let state = Mutex(State())
        /// While set, macOS answers nothing; ``answer()`` lets every waiting call go.
        private let stuck: DispatchSemaphore?

        init(stuck: Bool = false) { self.stuck = stuck ? DispatchSemaphore(value: 0) : nil }

        var status: SMAppService.Status { state.withLock { $0.status } }
        var calls: [String] { state.withLock { $0.calls } }
        var registerStatus: SMAppService.Status {
            get { state.withLock { $0.registerStatus } }
            set { state.withLock { $0.registerStatus = newValue } }
        }
        /// How many registers throw before one succeeds (macOS refusing the login item).
        var failures: Int {
            get { state.withLock { $0.failures } }
            set { state.withLock { $0.failures = newValue } }
        }

        func answer() { stuck?.signal() }

        @MainActor func agent(call: SystemServiceCall = SystemServiceCall(owner: "test.standbyAgentCall")) -> MobileStandbyAgent {
            MobileStandbyAgent(isBundled: { true }, service: .init(
                status: {
                    // Once let go, macOS answers every later call at once.
                    if let stuck = self.stuck { stuck.wait(); stuck.signal() }
                    return self.status
                },
                register: {
                    try self.state.withLock { state in
                        state.calls.append("register")
                        if state.failures > 0 { state.failures -= 1; throw Refused() }
                        state.status = state.registerStatus
                    }
                },
                unregister: { self.state.withLock { $0.calls.append("unregister"); $0.status = .notRegistered } }), call: call)
        }
    }

    static let account = IPhoneHostService.Account(userID: "user", teamID: "team", teamName: nil, email: "me@example.com")

    static func host(login: Login, directory: URL,
                     call: SystemServiceCall = SystemServiceCall(owner: "test.standbyAgentCall")) -> IPhoneHostService {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        host.dependencies = .init(executable: nil, baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test",
                                  buildSpace: .nightly, stateDirectory: directory, accessToken: { _ in throw CancellationError() },
                                  daemonSocket: { throw CancellationError() }, acpmux: { nil }, fileRoots: { [] },
                                  computerName: { "Mac" },
                                  standby: .init(directory: directory.appendingPathComponent("standby"), agent: login.agent(call: call)))
        host.setKeepAwake = { _ in }
        host.standby.wakeForNetworkAccess = { true }
        return host
    }

    static func until(_ condition: @MainActor () -> Bool) async throws {
        while !condition() {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    @Test func theLoginItemFollowsTheSettingOnlyWhileItApplies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == false && host.standby.isAgentSettled }
        #expect(login.calls.isEmpty, "off: no login item")
        #expect(host.pageJSON["standby"]?["line"] == .null)

        switches.startFromPhone = true
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        #expect(login.calls == ["register"])
        #expect(host.pageJSON["standby"]?["state"] == .string("on"))
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyOn))

        // Turning iPhone connections off takes the login item away; on again brings it back.
        switches.allowed = false
        try await Self.until { host.standby.applies == false && host.standby.isAgentSettled }
        #expect(login.calls == ["register", "unregister"])
        switches.allowed = true
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        // Signing out takes it away too.
        host.accountChanged(nil)
        try await Self.until { host.standby.applies == false && host.standby.isAgentSettled }
        #expect(login.calls == ["register", "unregister", "register", "unregister"])
        // A quit leaves it as it is: the helper is what keeps the Mac listed after the app quits.
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        host.stop()
        #expect(login.status == .enabled)
    }

    /// T45 (Aziz, 2026-12-06: "everything should be allowed by default"): with nothing written, a paired phone can
    /// start cmux, so the login item registers for a person who never touched the setting; their explicit off keeps it away.
    @Test(arguments: [false, true])
    func theLoginItemIsOnByDefaultAndAnExplicitOffKeepsItAway(explicitOff: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        let root: JSONValue = explicitOff ? .object(["mobile": .object(["startFromPhone": .bool(false)])]) : .object([:])
        let startFromPhone = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).mobile.startFromPhone
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == !explicitOff && host.standby.isAgentSettled }
        #expect(login.calls == (explicitOff ? [] : ["register"]))
        #expect(host.pageJSON["standby"]?["line"] == (explicitOff ? .null : .string(IPhoneHostStrings.standbyOn)))
    }

    /// The settings owner gives back an "off" T45's default hid (cmux-config `migrations::explicit_off`) as an exact
    /// `false` in the file, possibly after this launch already registered the login item from the new default: the
    /// item goes as soon as the file says off.
    @Test func aRestoredOffTakesAwayALoginItemTheNewDefaultRegistered() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        let read = { (root: JSONValue) in CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).mobile.startFromPhone }
        switches.startFromPhone = read(.object([:]))
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        #expect(login.calls == ["register"])

        switches.startFromPhone = read(.object(["mobile": .object(["startFromPhone": .bool(false)])]))
        try await Self.until { host.standby.applies == false && host.standby.isAgentSettled }
        #expect(login.calls == ["register", "unregister"])
        #expect(login.status == .notRegistered)
    }

    @Test func aLoginItemTheMacBlocksSaysWhereToAllowIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        login.registerStatus = .requiresApproval
        switches.startFromPhone = true
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        #expect(host.pageJSON["standby"]?["state"] == .string("needs_approval"))
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyNeedsApproval))
    }

    /// A login item macOS refused is registered again on its own after 30 s while the setting applies, so the line
    /// can say cmux keeps trying instead of asking the person to turn the setting off and on.
    @Test func aRefusedLoginItemIsRegisteredAgainOnItsOwn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        login.failures = 2
        switches.startFromPhone = true
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        let clock = ManualClock()
        host.standby.agentRetry = DemandTimer(owner: "test.standbyAgentRetry", clock: clock)
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        #expect(login.calls == ["register"])
        #expect(host.pageJSON["standby"]?["state"] == .string("failed"))
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyFailed))
        try await clock.waitForSleeper()
        clock.advance(by: IPhoneHostStandby.agentRetryDelay)
        try await Self.until { login.calls.count == 2 }
        // Still refused: it tries again after another 30 s, and then macOS takes it.
        try await clock.waitForSleeper()
        clock.advance(by: IPhoneHostStandby.agentRetryDelay)
        try await Self.until { host.standby.agentStatus == .on }
        #expect(login.calls == ["register", "register", "register"])
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyOn))
        // No retry is left waiting once it worked.
        clock.advance(by: .seconds(600))
        #expect(login.calls.count == 3)
    }

    /// macOS's login item service can be stuck and never answer. Then nothing is registered or removed, Settings says
    /// so instead of guessing, and cmux asks again later.
    @Test func aLoginItemMacOSDoesNotAnswerForIsLeftAloneAndAskedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(stuck: true), switches = Switches()
        defer { login.answer() }
        switches.startFromPhone = true
        let limit = ManualClock(), retry = ManualClock()
        let call = SystemServiceCall(owner: "test.standbyAgentCall", limit: .seconds(5), clock: limit)
        let host = Self.host(login: login, directory: directory, call: call)
        defer { host.stop() }
        host.standby.agentRetry = DemandTimer(owner: "test.standbyAgentRetry", clock: retry)
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true }
        #expect(host.standby.agentStatus == .checking)
        #expect(host.pageJSON["standby"]?["line"] == .null, "nothing is claimed before macOS answered")
        try await limit.waitForSleeper()
        limit.advance(by: .seconds(5))
        try await Self.until { host.standby.isAgentSettled }
        #expect(host.standby.agentStatus == .unknown)
        #expect(host.pageJSON["standby"]?["state"] == .string("unknown"))
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyUnknown))
        #expect(login.calls.isEmpty, "no answer: nothing registered or removed")
        // Still stuck at the next look: no second call waits behind the first.
        try await retry.waitForSleeper()
        retry.advance(by: IPhoneHostStandby.agentUnknownRetryDelay)
        try await retry.waitForSleeper()
        #expect(host.standby.agentStatus == .unknown)
        #expect(login.calls.isEmpty)
        // macOS answers again: the first call returns, and a later look registers the login item. A look that comes
        // before that call has returned finds it still out and asks once more after the same wait.
        login.answer()
        // Only a retry that is asleep is moved on: a timer that was just advanced still counts as scheduled until it fires.
        try await Self.until {
            if !retry.sleeperDeadlines.isEmpty { retry.advance(by: IPhoneHostStandby.agentUnknownRetryDelay) }
            return host.standby.agentStatus == .on
        }
        #expect(login.calls == ["register"])
        #expect(host.pageJSON["standby"]?["line"] == .string(IPhoneHostStrings.standbyOn))
    }

    /// The person's newest choice wins over the one macOS is still being asked about.
    @Test func turningItOffWhileMacOSIsAskedLeavesItOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(stuck: true), switches = Switches()
        defer { login.answer() }
        switches.startFromPhone = true
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true }
        switches.startFromPhone = false
        try await Self.until { host.standby.applies == false }
        login.answer()
        try await Self.until { host.standby.isAgentSettled }
        #expect(host.standby.agentStatus == .off)
        #expect(login.status == .notRegistered)
        #expect(host.pageJSON["standby"]?["line"] == .null)
    }

    /// A stop right before a new start, with no pause between: the stopped question neither takes the new start's
    /// wish nor leaves the status unanswered, whether the choice changed meanwhile or not.
    @Test(arguments: [true, false])
    func aStopRightBeforeANewStartStillGetsAnAnswer(signsInAgain: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        switches.startFromPhone = true
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { switches.allowed })
        host.standby.follow({ switches.startFromPhone }, host: host)
        host.accountChanged(Self.account)
        try await Self.until { host.standby.applies == true && host.standby.isAgentSettled }
        #expect(host.standby.agentStatus == .on)
        // No await from here to the new start: the first question's task has not run when it is stopped.
        host.accountChanged(nil)
        #expect(host.standby.applies == false)
        #expect(!host.standby.isAgentSettled)
        host.standby.stop()
        host.standby.follow({ switches.startFromPhone }, host: host)
        if signsInAgain { host.accountChanged(Self.account) }
        try await Self.until { host.standby.applies == signsInAgain && host.standby.isAgentSettled }
        #expect(host.standby.agentStatus == (signsInAgain ? .on : .off))
        #expect(login.calls == (signsInAgain ? ["register"] : ["register", "unregister"]))
    }

    @Test func theLastWakeIsNamed() {
        let standby = IPhoneHostStandby()
        standby.applies = true
        standby.agentStatus = .on
        let started = MobileHostStandby(state: .on, lastWake: .init(atMs: 1, phoneDeviceId: "p", name: "Aziz's iPhone", result: .starting))
        #expect(standby.line(reported: started) == "\(IPhoneHostStrings.standbyOn) \(IPhoneHostStrings.standbyLastStarted("Aziz's iPhone"))")
        let refused = MobileHostStandby(state: .on, lastWake: .init(
            atMs: 2, phoneDeviceId: "p", name: "Aziz's iPhone", result: .refused, reason: "stale"))
        #expect(standby.line(reported: refused) == "\(IPhoneHostStrings.standbyOn) \(IPhoneHostStrings.standbyLastRefused("Aziz's iPhone"))")
        #expect(standby.stateName(reported: MobileHostStandby(state: .failed, reason: "register_failed")) == "failed")
        #expect(standby.line(reported: MobileHostStandby(state: .failed, reason: "register_failed")) == IPhoneHostStrings.standbyFailed)
        // A build hostd can't start the app from: no retry fixes it, so the line says so instead of "keeps trying".
        #expect(standby.line(reported: MobileHostStandby(state: .failed, reason: "no_app")) == IPhoneHostStrings.standbyUnsupported)
        #expect(standby.stateName(reported: MobileHostStandby(state: .failed, reason: "no_standby_dir")) == "unsupported")
        standby.agentStatus = .notInBuild
        #expect(standby.line(reported: nil) == IPhoneHostStrings.standbyUnsupported)
        for line in [IPhoneHostStrings.standbyFailed, IPhoneHostStrings.standbyUnsupported] {
            #expect(!line.localizedCaseInsensitiveContains("try again") && !line.localizedCaseInsensitiveContains("retry"))
        }
        standby.agentStatus = .on
        standby.applies = false
        #expect(standby.line(reported: started) == nil, "nothing while the setting does not apply")
    }

    /// Sleep, said plainly: a phone cannot wake a sleeping Mac or start cmux on it; Wake for network access is reported as the
    /// Mac has it.
    @Test func theSleepLineIsHonest() {
        #expect(IPhoneHostStandby.sleepText(wakeForNetworkAccess: nil) == IPhoneHostStrings.sleepNoWake)
        #expect(IPhoneHostStandby.sleepText(wakeForNetworkAccess: true)
            == "\(IPhoneHostStrings.sleepNoWake) \(IPhoneHostStrings.sleepWompOn)")
        #expect(IPhoneHostStandby.sleepText(wakeForNetworkAccess: false)
            == "\(IPhoneHostStrings.sleepNoWake) \(IPhoneHostStrings.sleepWompOff)")
        let standby = IPhoneHostStandby()
        standby.wakeForNetworkAccess = { false }
        #expect(standby.page(allowed: false, reported: nil)["sleep"] == .null, "no sleep line while phones may not connect")
        #expect(standby.page(allowed: true, reported: nil)["sleep"]
            == .string("\(IPhoneHostStrings.sleepNoWake) \(IPhoneHostStrings.sleepWompOff)"))
    }

    /// A linked phone holds the Mac awake (with `phone.keepAwakeWhileConnected`), and its last link counts two more minutes.
    @Test func aPhoneLinkCountsTwoMinutesAfterItEnds() async throws {
        let standby = IPhoneHostStandby()
        let clock = ManualClock()
        var linked: [Bool] = []
        standby.linkGrace = DemandTimer(owner: "test.phoneLinkGrace", clock: clock)
        standby.setPhoneLinked = { linked.append($0) }
        standby.phoneLinksChanged(linked: true)
        #expect(linked == [true])
        standby.phoneLinksChanged(linked: false)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(119))
        #expect(linked == [true])
        // A relink inside the grace keeps the hold with no gap.
        standby.phoneLinksChanged(linked: true)
        standby.phoneLinksChanged(linked: false)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(120))
        try await Self.until { linked.count == 3 }
        #expect(linked == [true, true, false])
        // Stopping the app lets the Mac sleep at once.
        standby.phoneLinksChanged(linked: true)
        standby.stop()
        #expect(linked == [true, true, false, true, false])
    }
}
