import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextApp
@testable import CmuxNextOnboarding
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct LaunchContinuityTests {
    private func withProfile(_ body: (UserDefaults, URL) throws -> Void) throws {
        let id = "LaunchContinuityTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: id))
        let folder = FileManager.default.temporaryDirectory.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        try Data("{}".utf8).write(to: folder.appending(path: "session-com.cmuxterm.app.json"))
        try body(defaults, folder)
    }

    private func launch(_ defaults: UserDefaults, _ folder: URL?, priorVersion: Bool = false,
                        arguments: [String] = [], voiceOver: Bool = false, sidebar: URL? = nil, config: URL? = nil) -> AppEnvironment {
        let id = LaunchIdentity(bundleID: "com.cmuxterm.app", tag: nil, socketPath: "/tmp/launch-continuity.sock")
        var env = AppEnvironment.current([:], arguments: ["cmux"] + arguments, launch: id)
        let known = FirstLaunchOnboarding(defaults: defaults).hasPriorInstall(hasVersionRecord: priorVersion, savedSidebar: sidebar)
        env.openFirstLaunchOnboarding(screenReader: voiceOver, hasExistingInstall: known, defaults: defaults,
                                      isDebugBuild: false, classicSessions: folder, classicConfig: config)
        return env
    }

    @Test(arguments: ["2", "2.0", "2.0.0", "2.0.0-rc.12", "2.0.0-nightly.15", "2.0.1", "2.1.0", "3.0.0", "unknown", "-"])
    func anOldClassicSaveDoesNotTurnAV2UpdateIntoAnUpgrade(version: String) throws {
        try withProfile { defaults, folder in
            defaults.set(version, forKey: "onboarding.v2.lastLaunchVersion")
            defaults.set(false, forKey: FirstLaunchOnboarding.finishedKey)
            let env = launch(defaults, folder)
            #expect(!env.classicUpgrade && !env.showsClassicWelcome)
            #expect(!env.setupModalOnboarding && !env.immersiveOnboarding)
            #expect(env.offersWorkStyle && !env.needsInitialWorkspace)
        }
    }

    @Test func aSavedV2SidebarSurvivesErasedDefaultsAndAnOldClassicSave() throws {
        try withProfile { defaults, folder in
            let sidebar = folder.appending(path: SidebarSnapshotFile.fileName)
            try Data("{}".utf8).write(to: sidebar)
            let env = launch(defaults, folder, sidebar: sidebar)
            #expect(env.resumeClassicImportOnly && !env.needsInitialWorkspace)
            #expect(!env.classicUpgrade && !env.setupModalOnboarding && !env.immersiveOnboarding)
        }
    }

    @Test func unrelatedSettingsFileDoesNotStartClassicUpgrade() throws {
        try withProfile { defaults, folder in
            try Data("{}".utf8).write(to: folder.appending(path: "settings.json"))
            let fresh = launch(defaults, nil, config: folder)
            #expect(!fresh.classicUpgrade && !fresh.showsClassicWelcome && fresh.setupModalOnboarding)
        }
    }

    @Test func settingsOnlyClassicGetsTheWelcomeOnce() throws {
        try withProfile { defaults, folder in
            try Data("{}".utf8).write(to: folder.appending(path: "cmux.json"))
            let upgrade = launch(defaults, nil, config: folder)
            #expect(upgrade.showsClassicWelcome && !upgrade.immersiveOnboarding)
            let store = FirstLaunchOnboarding(defaults: defaults)
            store.recordClassicWelcomeShown()
            store.recordClassicRestored()
            let later = launch(defaults, nil, config: folder)
            #expect(!later.setupModalOnboarding && later.offersWorkStyle && later.resumeClassicImportOnly)
        }
    }

    @Test func versionHistorySurvivesMissingOnboardingFlags() throws {
        try withProfile { defaults, folder in
            let env = launch(defaults, folder, priorVersion: true)
            #expect(!env.classicUpgrade && !env.setupModalOnboarding && !env.immersiveOnboarding)
            #expect(env.offersWorkStyle)
        }
    }

    @Test func previousTourAloneDoesNotReplaySetupOrStartMigration() throws {
        try withProfile { defaults, folder in
            defaults.set(true, forKey: FirstLaunchOnboarding.demoFinishedKey)
            let env = launch(defaults, folder)
            #expect(!env.classicUpgrade && !env.showsClassicWelcome && !env.setupModalOnboarding)
            #expect(env.offersWorkStyle && !env.needsInitialWorkspace)
        }
    }

    @Test func aV2SetupCompletionSurvivesLossOfTheOlderFinishedFlag() throws {
        try withProfile { defaults, folder in
            defaults.set(true, forKey: FirstLaunchOnboarding.setupModalFinishedKey)
            let env = launch(defaults, folder)
            #expect(!env.classicUpgrade && !env.showsClassicWelcome && !env.setupModalOnboarding)
            #expect(!env.immersiveOnboarding && !env.offersWorkStyle)
        }
    }

    @Test(arguments: [true, false])
    func suppressedUpgradeCanWelcomeOnTheNextOrdinaryLaunch(voiceOver: Bool) throws {
        try withProfile { defaults, folder in
            let suppressed = launch(defaults, folder, arguments: voiceOver ? [] : ["--skip-onboarding"], voiceOver: voiceOver)
            #expect(suppressed.classicUpgrade && !suppressed.showsClassicWelcome)
            #expect(!suppressed.setupModalOnboarding && !suppressed.offersWorkStyle)
            let visible = launch(defaults, nil)
            #expect(visible.showsClassicWelcome && !visible.immersiveOnboarding)
        }
    }

    @Test func quitAfterWelcomePaintLeavesOnlyTheTipUntilSetupEnds() throws {
        try withProfile { defaults, folder in
            let store = FirstLaunchOnboarding(defaults: defaults)
            let upgrade = launch(defaults, folder)
            #expect(upgrade.showsClassicWelcome && !upgrade.immersiveOnboarding)
            store.recordClassicWelcomeShown()
            store.recordClassicRestored()
            for _ in 0..<2 {
                let later = launch(defaults, folder)
                #expect(!later.showsClassicWelcome && !later.setupModalOnboarding && later.offersWorkStyle)
            }
            store.markSetupModalFinished()
            let finished = launch(defaults, folder)
            #expect(!finished.offersWorkStyle && !finished.setupModalOnboarding && !finished.immersiveOnboarding)
        }
    }

    @Test func cleanInstallOpensSetupOnceAndNeverInvokesATour() throws {
        try withProfile { defaults, _ in
            let fresh = launch(defaults, nil)
            #expect(fresh.needsInitialWorkspace && fresh.setupModalOnboarding && !fresh.showsClassicWelcome)
            #expect(!fresh.immersiveOnboarding && !fresh.offersWorkStyle)
            FirstLaunchOnboarding(defaults: defaults).markSetupModalFinished()
            defaults.set(false, forKey: FirstLaunchOnboarding.finishedKey)
            let update = launch(defaults, nil)
            #expect(!update.setupModalOnboarding && !update.needsInitialWorkspace && !update.offersWorkStyle)
        }
    }
}
