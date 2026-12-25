import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextApp
@testable import CmuxNextOnboarding
import Foundation
import Testing

/// Restoring a Classic session and showing its welcome can occur on separate launches.
@MainActor @Suite(.serialized)
struct FirstLaunchClassicUpgradeTests {
    private func withTempDefaults(_ label: String, _ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "FirstLaunchClassicUpgradeTests.\(label).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    private func classicSessionsFolder(_ files: [String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cn-classic-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in files {
            let file = folder.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }
        return folder
    }

    @Test func classicSaveTheImportReadsMarksAClassicUser() throws {
        let classic = try classicSessionsFolder(["session-com.cmuxterm.app.json"])
        // Classic quit with no window (it removes the main file) or crashed mid-save: the copy remains.
        let previousOnly = try classicSessionsFolder(["session-com.cmuxterm.app.nightly-previous.json"])
        let archived = try classicSessionsFolder(["session-history/session-com.cmuxterm.app-1765900000000-w1-p2.json"])
        // Classic debug builds' saves are never restored, so they make no upgrade.
        let debugOnly = try classicSessionsFolder(["session-com.cmuxterm.app.debug.my-tag.json", "session-history/session-com.cmuxterm.app.debug.x-1765900000000.json"])
        let none = try classicSessionsFolder(["session-com.example.other.json", "dock.json", "session-history/notes.txt"])
        defer { [classic, previousOnly, archived, debugOnly, none].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(FirstLaunchOnboarding.classicSessionExists(in: classic))
        #expect(FirstLaunchOnboarding.classicSessionExists(in: previousOnly))
        #expect(FirstLaunchOnboarding.classicSessionExists(in: archived))
        #expect(!FirstLaunchOnboarding.classicSessionExists(in: debugOnly))
        #expect(!FirstLaunchOnboarding.classicSessionExists(in: none))
        #expect(!FirstLaunchOnboarding.classicSessionExists(in: classic.appending(path: "missing")))
    }

    @Test func classicGetsTheWelcomeInsteadOfTheWalk() async throws {
        for steps in [OnboardingWindowPresenter.LaunchSteps.standard, .firstRun] {
            try await withTempDefaults("welcome") { defaults in
                let store = FirstLaunchOnboarding(defaults: defaults)
                store.recordClassicUpgrade()
                let build = LaunchIdentity(bundleID: "com.cmuxterm.app", tag: nil, socketPath: "/tmp/test.sock").build
                #expect(FirstLaunchOnboarding.resolveAtLaunch(build: build, steps: steps, hasExistingInstall: true, defaults: defaults) == .classicWelcome)
            }
        }
    }

    @Test func classicUpdateWelcomesOnceAndFreshInstallOpensSetup() async throws {
        let classic = try classicSessionsFolder(["session-com.cmuxterm.app.nightly.json"])
        let empty = try classicSessionsFolder([])
        defer { [classic, empty].forEach { try? FileManager.default.removeItem(at: $0) } }
        let nightlyLaunch = LaunchIdentity(bundleID: "com.cmuxterm.app.nightly", tag: nil, socketPath: "/tmp/nightly.sock")
        try await withTempDefaults("classic-upgrade") { defaults in
            var update = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            update.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: classic)
            #expect(!update.immersiveOnboarding && !update.offersWorkStyle)
            #expect(update.showsClassicWelcome && update.setupModalOnboarding)
            FirstLaunchOnboarding(defaults: defaults).recordClassicWelcomeShown()
            #expect(update.classicUpgrade)
            #expect(FirstLaunchOnboarding(defaults: defaults).isFinished)

            // The next launch remembers it, even once classic's session is gone.
            var later = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            later.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: empty)
            #expect(!later.immersiveOnboarding && !later.showsClassicWelcome)
            #expect(!later.setupModalOnboarding && !later.offersWorkStyle)
            #expect(later.classicUpgrade)

            // Only the upgrade's own restore goes unasked: after it ran, later classic saves are asked about.
            let onboarding = FirstLaunchOnboarding(defaults: defaults)
            #expect(onboarding.classicRestorePending)
            onboarding.recordClassicRestored()
            #expect(!onboarding.classicRestorePending)
            #expect(onboarding.isClassicUpgrade)
        }
        try await withTempDefaults("new-person") { defaults in
            var fresh = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            fresh.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: empty)
            #expect(fresh.setupModalOnboarding && !fresh.showsClassicWelcome && !fresh.immersiveOnboarding)
            #expect(!fresh.classicUpgrade)
        }
        try await withTempDefaults("walked-before") { defaults in
            // A NEXT person who already finished the walk is not turned into a classic upgrade later.
            FirstLaunchOnboarding(defaults: defaults).markFinished()
            var walked = AppEnvironment.current([:], arguments: ["cmux"], launch: nightlyLaunch)
            walked.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: classic)
            #expect(!walked.classicUpgrade)
        }
    }

    @Test func backgroundRestoreDoesNotConsumeWelcomeOrRepeatIt() async throws {
        let classic = try classicSessionsFolder(["session-com.cmuxterm.app-previous.json"])
        defer { try? FileManager.default.removeItem(at: classic) }
        let launch = LaunchIdentity(bundleID: "com.cmuxterm.app", tag: nil, socketPath: "/tmp/upgrade.sock")
        try await withTempDefaults("background-classic") { defaults in
            let store = FirstLaunchOnboarding(defaults: defaults)
            var background = AppEnvironment.current(["CMUX_NEXT_NO_ACTIVATE": "1"], arguments: ["cmux"], launch: launch)
            background.openFirstLaunchOnboarding(screenReader: false, defaults: defaults, isDebugBuild: false, classicSessions: classic)
            #expect(background.classicUpgrade && !background.setupModalOnboarding)
            #expect(store.classicWelcomePending && store.classicRestorePending)
            store.recordClassicRestored()
            #expect(!store.classicRestorePending && store.classicWelcomePending)
            #expect(FirstLaunchOnboarding.resolveAtLaunch(build: launch.build, steps: .standard,
                hasExistingInstall: true, relaunchBehind: true, defaults: defaults) == .classicWelcome)
            #expect(store.classicWelcomePending)

            var foreground = AppEnvironment.current([:], arguments: ["cmux"], launch: launch)
            foreground.openFirstLaunchOnboarding(screenReader: false, hasExistingInstall: true, defaults: defaults, isDebugBuild: false)
            #expect(foreground.showsClassicWelcome && foreground.setupModalOnboarding)
            #expect(!foreground.offersWorkStyle && !foreground.immersiveOnboarding)
            store.recordClassicWelcomeShown()
            #expect(!store.classicWelcomePending && !store.isSetupModalFinished)
            store.recordClassicUpgrade()
            #expect(!store.classicWelcomePending)
            // The welcome is consumed. Only the non-blocking setup tip remains.
            #expect(FirstLaunchOnboarding.resolveAtLaunch(build: launch.build, steps: .standard, hasExistingInstall: true, defaults: defaults) == .sidebarNotice)
        }
    }

    @Test func earlierV2UpgradeGetsTheSidebarOfferWithoutReplayingTheWelcome() async throws {
        try await withTempDefaults("already-on-v2") { defaults in
            // The first v2 launch predates the welcome.
            defaults.set(true, forKey: FirstLaunchOnboarding.classicUpgradeKey)
            defaults.set(true, forKey: FirstLaunchOnboarding.finishedKey)
            let store = FirstLaunchOnboarding(defaults: defaults)
            let launch = LaunchIdentity(bundleID: "com.cmuxterm.app", tag: nil, socketPath: "/tmp/test.sock")
            @MainActor func action(background: Bool = false) -> FirstLaunchOnboarding.LaunchAction {
                FirstLaunchOnboarding.resolveAtLaunch(build: launch.build, steps: .standard,
                    hasExistingInstall: store.hasPriorInstall(hasVersionRecord: true), noActivate: background, defaults: defaults)
            }

            #expect(action() == .none, "wait for the original restore to finish")
            store.recordClassicRestored()
            #expect(action(background: true) == .none)
            #expect(action() == .sidebarNotice)
            #expect(!store.classicWelcomePending && !store.classicRestorePending)
            store.markSetupModalFinished()
            #expect(action() == .none)
        }
    }

    @Test func classicUpgradeOnlyRunsAcrossThePreTwoToTwoTransition() async throws {
        let classic = try classicSessionsFolder(["session-com.cmuxterm.app.json"])
        defer { try? FileManager.default.removeItem(at: classic) }
        try await withTempDefaults("version-gate-old") { defaults in
            defaults.set("1.9.9", forKey: "onboarding.v2.lastLaunchVersion")
            #expect(FirstLaunchOnboarding(defaults: defaults).classicUpgrade(
                steps: .standard, classicSessions: classic, currentVersion: "2.0.0"))
        }
        try await withTempDefaults("version-gate-new") { defaults in
            defaults.set("2.0.0", forKey: "onboarding.v2.lastLaunchVersion")
            #expect(!FirstLaunchOnboarding(defaults: defaults).classicUpgrade(
                steps: .standard, classicSessions: classic, currentVersion: "2.0.1"))
        }
    }
}
