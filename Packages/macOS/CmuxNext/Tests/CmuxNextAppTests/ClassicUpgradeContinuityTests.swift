import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextOnboarding
import Foundation
import Testing

extension ClassicUpgradeSimulationTests {
    /// A v2 update can still see a Classic save after the onboarding flags disappear.
    /// A run that already started must finish. A new one needs an explicit import.
    @Test(arguments: [false, true])
    func returningV2OnlyResumesAnInterruptedClassicImport(interrupted: Bool) async throws {
        let mac = try ClassicUpgradeSimulator.Mac()
        let profile = ClassicUpgradeProfile.small
        try mac.save(profile)
        let before = try mac.classicDigest()
        let suite = "ClassicUpgradeContinuityTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("2.0.0", forKey: "onboarding.v2.lastLaunchVersion")
        let identity = LaunchIdentity(bundleID: "com.cmuxterm.app", tag: nil,
                                      socketPath: mac.root.appendingPathComponent("v2.sock").path)
        var environment = AppEnvironment.current([:], arguments: ["cmux"], launch: identity)
        let existing = FirstLaunchOnboarding(defaults: defaults).hasPriorInstall(hasVersionRecord: false)
        environment.openFirstLaunchOnboarding(screenReader: false, hasExistingInstall: existing, defaults: defaults,
                                              isDebugBuild: false, classicSessions: mac.classic)
        #expect(!environment.classicUpgrade && !environment.setupModalOnboarding && !environment.immersiveOnboarding)

        let sim = try ClassicUpgradeSimulator(mac: mac, environment: environment)
        sim.services.onboarding.firstLaunchDefaults = defaults
        sim.services.onboarding.classicMigrationConfirmation = nil
        var settingsImports = 0
        sim.services.onboarding.importClassicSettings = { settingsImports += 1 }
        if interrupted {
            try FileManager.default.createDirectory(at: mac.migration, withIntermediateDirectories: true)
            try mac.writeLedger(ClassicTestLedger(state: "inProgress", runs: 1))
        }
        let launch = await sim.launch()
        #expect(launch.failure == nil, "\(String(describing: launch.failure))")
        let restored = try #require(launch.outcome)
        var own = Set<String>()
        if interrupted {
            #expect(restored.decision == .resume)
            #expect(restored.opened.count == profile.expectedCount)
        } else {
            #expect(restored.opened.isEmpty && settingsImports == 0)
            #expect(!FileManager.default.fileExists(atPath: mac.ledger.path))
            own = Set(sim.made().keys).subtracting(restored.opened)
            let imported = try await sim.manualImport()
            #expect(imported.opened.count == profile.expectedCount)
        }
        #expect(settingsImports == 1)
        let again = try await sim.manualImport()
        #expect(again.opened.isEmpty)
        await sim.settle()
        #expect(own.isSubset(of: Set(sim.made().keys)))
        try await sim.verify(profile, classicBefore: before, ignoring: own)
        await sim.shutdown()
    }
}
