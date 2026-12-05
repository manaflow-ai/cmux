import CmuxNextCompat
import CmuxNextMobile
@testable import CmuxNextMobileHost
import CmuxNextWakeupsTestSupport
import Foundation
import Observation
import ServiceManagement
import Synchronization
import Testing

/// Starting cmux from a phone (`mobile.startFromPhone`, off by default; cmux-next-ios PROTOCOL.md and
/// SECURITY.md "Starting cmux from a phone") and `phone.keepAwakeWhileConnected`, the Mac app's half: the
/// login item follows the setting only while iPhone connections are on for a signed-in account, Settings
/// says where it stands and what sleep means, and a linked phone holds the Mac awake for two more minutes.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneStartFromPhoneTests {
    @Observable @MainActor final class Switches {
        var allowed = true
        var startFromPhone = false
    }

    /// The SMAppService calls the agent made, and the status it reports.
    @MainActor final class Login {
        var status: SMAppService.Status = .notRegistered
        var calls: [String] = []
        var registerStatus: SMAppService.Status = .enabled
        var agent: MobileStandbyAgent {
            MobileStandbyAgent(isBundled: { true }, service: .init(
                status: { self.status },
                register: { self.calls.append("register"); self.status = self.registerStatus },
                unregister: { self.calls.append("unregister"); self.status = .notRegistered }))
        }
    }

    static let account = IPhoneHostService.Account(userID: "user", teamID: "team", teamName: nil, email: "me@example.com")

    static func host(login: Login, directory: URL) -> IPhoneHostService {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        host.dependencies = .init(executable: nil, baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test",
                                  buildSpace: .nightly, stateDirectory: directory, accessToken: { _ in throw CancellationError() },
                                  daemonSocket: { throw CancellationError() }, acpmux: { nil }, fileRoots: { [] },
                                  computerName: { "Mac" }, standbyDirectory: directory.appendingPathComponent("standby"),
                                  standbyAgent: login.agent)
        host.setKeepAwake = { _ in }
        host.wakeForNetworkAccess = { true }
        return host
    }

    static func until(_ condition: @MainActor () -> Bool) async {
        while !condition() { await Task.yield() }
    }

    @Test func theLoginItemFollowsTheSettingOnlyWhileItApplies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let login = Login(), switches = Switches()
        let host = Self.host(login: login, directory: directory)
        defer { host.stop() }
        host.follow(allowed: { switches.allowed })
        host.followStartFromPhone { switches.startFromPhone }
        host.accountChanged(Self.account)
        await Self.until { host.standbyApplies == false }
        #expect(login.calls.isEmpty, "off by default: no login item")
        #expect(host.pageJSON["standby"] == .null)

        switches.startFromPhone = true
        await Self.until { host.standbyApplies == true }
        #expect(login.calls == ["register"])
        #expect(host.pageJSON["standby_state"] == .string("on"))
        #expect(host.pageJSON["standby"] == .string(IPhoneHostStrings.standbyOn))

        // Turning iPhone connections off takes the login item away; on again brings it back.
        switches.allowed = false
        await Self.until { host.standbyApplies == false }
        #expect(login.calls == ["register", "unregister"])
        switches.allowed = true
        await Self.until { host.standbyApplies == true }
        // Signing out takes it away too.
        host.accountChanged(nil)
        await Self.until { host.standbyApplies == false }
        #expect(login.calls == ["register", "unregister", "register", "unregister"])
        // A quit leaves it as it is: the helper is what keeps the Mac listed after the app quits.
        host.accountChanged(Self.account)
        await Self.until { host.standbyApplies == true }
        host.stop()
        #expect(login.status == .enabled)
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
        host.followStartFromPhone { switches.startFromPhone }
        host.accountChanged(Self.account)
        await Self.until { host.standbyApplies == true }
        #expect(host.pageJSON["standby_state"] == .string("needs_approval"))
        #expect(host.pageJSON["standby"] == .string(IPhoneHostStrings.standbyNeedsApproval))
    }

    @Test func theLastWakeIsNamed() {
        let host = IPhoneHostService(loginKeychain: LoginKeychain())
        host.standbyApplies = true
        host.standbyAgentStatus = .on
        host.applyForTests(.standbyState(MobileHostStandby(state: .on, lastWake: .init(
            atMs: 1, phoneDeviceId: "p", name: "Aziz's iPhone", result: .starting))))
        #expect(host.standbyText == "\(IPhoneHostStrings.standbyOn) \(IPhoneHostStrings.standbyLastStarted("Aziz's iPhone"))")
        host.applyForTests(.standbyState(MobileHostStandby(state: .on, lastWake: .init(
            atMs: 2, phoneDeviceId: "p", name: "Aziz's iPhone", result: .refused, reason: "stale"))))
        #expect(host.standbyText == "\(IPhoneHostStrings.standbyOn) \(IPhoneHostStrings.standbyLastRefused("Aziz's iPhone"))")
        host.applyForTests(.standbyState(MobileHostStandby(state: .failed, reason: "register_failed")))
        #expect(host.standbyStateName == "failed")
    }

    /// Sleep, said plainly: a phone cannot reach or wake a sleeping Mac; Wake for network access is reported as the Mac has it.
    @Test func theSleepLineIsHonest() {
        #expect(IPhoneHostService.sleepText(wakeForNetworkAccess: nil) == IPhoneHostStrings.sleepUnreachable)
        #expect(IPhoneHostService.sleepText(wakeForNetworkAccess: true)
            == "\(IPhoneHostStrings.sleepUnreachable) \(IPhoneHostStrings.sleepWompOn)")
        #expect(IPhoneHostService.sleepText(wakeForNetworkAccess: false)
            == "\(IPhoneHostStrings.sleepUnreachable) \(IPhoneHostStrings.sleepWompOff)")
    }

    /// A linked phone holds the Mac awake (with `phone.keepAwakeWhileConnected`), and its last link counts two more minutes.
    @Test func aPhoneLinkCountsTwoMinutesAfterItEnds() async throws {
        let host = IPhoneHostService(loginKeychain: LoginKeychain())
        let clock = ManualClock()
        var linked: [Bool] = []
        host.phoneLinkClock = clock
        host.setPhoneLinked = { linked.append($0) }
        host.phoneLinksChanged(linked: true)
        #expect(linked == [true])
        host.phoneLinksChanged(linked: false)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(119))
        #expect(linked == [true])
        // A relink inside the grace keeps the hold with no gap.
        host.phoneLinksChanged(linked: true)
        host.phoneLinksChanged(linked: false)
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(120))
        await Self.until { linked.count == 3 }
        #expect(linked == [true, true, false])
    }
}
