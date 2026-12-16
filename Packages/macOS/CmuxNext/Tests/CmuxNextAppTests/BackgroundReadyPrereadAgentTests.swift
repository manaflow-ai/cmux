@testable import CmuxNextOnboarding
@testable import CmuxNextQuit
import CmuxNextSettings
import Foundation
import ServiceManagement
import Testing

/// The login-time pre-read agent (`app.backgroundReady` = `warmAtLogin`; Leo 2026-11-18, ask-b2b0f899c1): it is
/// registered only when asked, unregistered when the setting moves away, left alone when already as asked, and a
/// build without the reader says so instead of registering anything.
@MainActor
struct BackgroundReadyPrereadAgentTests {
    final class Fake {
        var status: SMAppService.Status
        var statusAfterRegister: SMAppService.Status = .enabled
        var registers = 0
        var unregisters = 0
        var opened = 0
        init(_ status: SMAppService.Status) { self.status = status }
    }

    private static func agent(_ fake: Fake, bundled: Bool = true) -> BackgroundReadyPrereadAgent {
        BackgroundReadyPrereadAgent(
            isBundled: { bundled },
            service: .init(status: { fake.status },
                           register: { fake.registers += 1; fake.status = fake.statusAfterRegister },
                           unregister: { fake.unregisters += 1; fake.status = .notRegistered },
                           openLoginItems: { fake.opened += 1 }))
    }

    @Test func offWithNothingRegisteredDoesNothing() {
        let fake = Fake(.notRegistered)
        #expect(Self.agent(fake).apply(registers: false) == .unchanged)
        #expect(fake.registers == 0 && fake.unregisters == 0)
    }

    @Test func warmAtLoginRegistersOnceAndThenLeavesItAlone() {
        let fake = Fake(.notRegistered)
        let mode = BackgroundReadyRules.mode("warmAtLogin")
        #expect(mode == .warmAtLogin)
        #expect(!BackgroundReadyRules.registersLoginItem(mode))
        #expect(Self.agent(fake).apply(registers: BackgroundReadyRules.registersPrereadAgent(mode)) == .registered)
        #expect(Self.agent(fake).apply(registers: true) == .unchanged)
        #expect(fake.registers == 1)
    }

    @Test(arguments: [SMAppService.Status.enabled, .requiresApproval])
    func switchingAwayUnregisters(_ status: SMAppService.Status) {
        let fake = Fake(status)
        #expect(Self.agent(fake).apply(registers: false) == .unregistered)
        #expect(fake.unregisters == 1)
        #expect(Self.agent(fake).apply(registers: false) == .unchanged)
    }

    @Test func aBuildWithoutTheReaderRegistersNothing() {
        let fake = Fake(.notFound)
        #expect(Self.agent(fake, bundled: false).apply(registers: true) == .notInBuild)
        #expect(fake.registers == 0)
    }

    @Test func approvalOpensLoginItemsOnlyRightAfterRegistering() {
        let fake = Fake(.notRegistered)
        fake.statusAfterRegister = .requiresApproval
        #expect(Self.agent(fake).apply(registers: true) == .requiresApproval)
        #expect(fake.opened == 1)
        // The next launch, still waiting for approval: no second System Settings window.
        #expect(Self.agent(fake).apply(registers: true) == .requiresApproval)
        #expect(fake.opened == 1 && fake.registers == 1)
    }

    private static func mainApp(_ fake: Fake) -> BackgroundReadyLoginItem.Service {
        .init(status: { fake.status },
              register: { fake.registers += 1; fake.status = fake.statusAfterRegister },
              unregister: { fake.unregisters += 1; fake.status = .notRegistered })
    }

    @Test(arguments: [SMAppService.Status.enabled, .requiresApproval])
    func existingOpenAtLoginSurvivesModeChanges(_ status: SMAppService.Status) throws {
        let suite = "BackgroundReadyLoginItemTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = Fake(status)
        let service = Self.mainApp(fake)
        for mode in [BackgroundReadyRules.Mode.off, .afterQuitAndLogin, .warmAtLogin, .afterQuit, .off] {
            BackgroundReadyLoginItem.apply(registers: BackgroundReadyRules.registersLoginItem(mode),
                                           defaults: defaults, service: service)
            let action = BackgroundReadyLoginItem.launchAction(mode, launchedAsLoginItem: true, defaults: defaults)
            #expect(action == (mode == .afterQuitAndLogin ? .startHidden : .normal))
        }
        #expect(fake.registers == 0 && fake.unregisters == 0)
        #expect(!defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
    }

    @Test(arguments: [SMAppService.Status.enabled, .requiresApproval, .notRegistered])
    func explicitOnboardingChoiceAlreadyInEffectSupersedesStayReady(_ status: SMAppService.Status) throws {
        let suite = "BackgroundReadyLoginItemTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = Fake(status)
        defaults.set(true, forKey: BackgroundReadySetting.ownsLoginItemKey)
        LaunchAtLoginItem.set(status != .notRegistered, defaults: defaults, status: { fake.status }) {
            throw CancellationError()
        }
        #expect(!defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
        #expect(BackgroundReadyLoginItem.launchAction(.off, launchedAsLoginItem: true, defaults: defaults) == .normal)
        BackgroundReadyLoginItem.apply(registers: false, defaults: defaults, service: Self.mainApp(fake))
        #expect(fake.unregisters == 0)
    }

    @Test func failedOnboardingRemovalKeepsOwnershipUntilSuccess() throws {
        let suite = "BackgroundReadyLoginItemTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: BackgroundReadySetting.ownsLoginItemKey)
        LaunchAtLoginItem.set(false, defaults: defaults, status: { .enabled }) { throw CancellationError() }
        #expect(defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
        LaunchAtLoginItem.set(false, defaults: defaults, status: {
            Issue.record("Successful changes need no synchronous status read")
            return .notRegistered
        }) {}
        #expect(!defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
    }

    @Test func onlyOurOwnLoginItemIsRemovedAndFailuresCanRetry() throws {
        let suite = "BackgroundReadyLoginItemTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = Fake(.notRegistered)
        let service = Self.mainApp(fake)
        var failing = service
        failing.register = { throw CancellationError() }
        failing.unregister = { throw CancellationError() }
        var off = service
        off.status = {
            Issue.record("Off queried the main app without a registration")
            return .notRegistered
        }
        BackgroundReadyLoginItem.apply(registers: false, defaults: defaults, service: off)
        BackgroundReadyLoginItem.apply(registers: true, defaults: defaults, service: failing)
        #expect(!defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
        BackgroundReadyLoginItem.apply(registers: true, defaults: defaults, service: service)
        BackgroundReadyLoginItem.apply(registers: true, defaults: defaults, service: service)
        #expect(fake.registers == 1)
        #expect(BackgroundReadyLoginItem.launchAction(.off, launchedAsLoginItem: false, defaults: defaults) == .normal)
        #expect(BackgroundReadyLoginItem.launchAction(.off, launchedAsLoginItem: true, defaults: defaults) == .exitAndUnregister)
        BackgroundReadyLoginItem.apply(registers: false, defaults: defaults, service: failing)
        #expect(defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
        BackgroundReadyLoginItem.apply(registers: false, defaults: defaults, service: service)
        BackgroundReadyLoginItem.apply(registers: false, defaults: defaults, service: service)
        #expect(fake.unregisters == 1)
        #expect(!defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey))
    }
}
