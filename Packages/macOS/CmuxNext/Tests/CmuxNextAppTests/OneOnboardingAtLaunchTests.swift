import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextOnboarding
@testable import CmuxNextSettings
import Foundation
import Testing

/// A fresh profile shows exactly one onboarding: the immersive onboarding, from the one launch entry point
/// (``OnboardingWindowPresenter/showLaunchSteps(_:isFirstRun:forced:defaults:onboarding:)``). The old Make cmux
/// Yours sheet showed beside it because each had its own gate (`--immersive-onboarding` for the new flow, a
/// `home.firstRun.makeItYoursShown` flag for the old); no tool window opens at launch any more.
@MainActor @Suite struct OneOnboardingAtLaunchTests {
    private typealias Steps = OnboardingWindowPresenter.LaunchSteps

    /// A launch with a presenter that records every tool window and a count of onboardings shown.
    @MainActor private final class Launch {
        var windows: [OnboardingModel.Step] = []
        var onboardings = 0
        lazy var presenter = OnboardingWindowPresenter(makeModel: { OnboardingModel(services: MockOnboardingServices(), step: $0) },
                                                       activeLook: nil, present: { [unowned self] in windows.append($0.model.step) })
        func run(_ steps: Steps, isFirstRun: Bool, forced: Bool = false, defaults: UserDefaults) async -> Bool {
            await presenter.showLaunchSteps(steps, isFirstRun: isFirstRun, forced: forced, defaults: defaults) { [unowned self] in onboardings += 1 }
        }
    }

    private func defaults() throws -> UserDefaults {
        let suite = "OneOnboardingAtLaunchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func aFreshProfileShowsExactlyOneOnboardingAndNoToolWindow() async throws {
        let profile = try defaults()
        let launch = Launch()
        let plain = AppEnvironment.current([:], arguments: ["cmux"]).launchSteps
        #expect(await launch.run(plain, isFirstRun: true, defaults: profile) == false)
        #expect(launch.onboardings == 1, "a fresh profile gets the immersive onboarding")
        #expect(launch.windows.isEmpty, "and no Make cmux Yours (or any) tool window beside it")

        // The next launch, and one that still looks like a first run, shows none.
        #expect(await launch.run(plain, isFirstRun: false, defaults: profile) == false)
        #expect(await launch.run(plain, isFirstRun: true, defaults: profile) == false)
        #expect(launch.onboardings == 1 && launch.windows.isEmpty)
    }

    @Test func anUpgradeOrAnEarlierMakeCmuxYoursNeverShowsIt() async throws {
        let upgraded = try defaults()
        let launch = Launch()
        _ = await launch.run(.standard, isFirstRun: false, defaults: upgraded)
        #expect(upgraded.bool(forKey: FirstRunOnboarding.shownKey), "an upgrade marks it decided")
        _ = await launch.run(.standard, isFirstRun: true, defaults: upgraded)
        #expect(launch.onboardings == 0)

        // A Mac that saw the old sheet on its first run has had its onboarding.
        let earlier = try defaults()
        earlier.set(true, forKey: "home.firstRun.makeItYoursShown")
        _ = await launch.run(.standard, isFirstRun: true, defaults: earlier)
        #expect(launch.onboardings == 0 && launch.windows.isEmpty)
    }

    @Test func captureBuildsSkipItAndTheFlagForcesIt() async throws {
        let profile = try defaults()
        let launch = Launch()
        for steps in [AppEnvironment.current(["CMUX_NEXT_SKIP_ONBOARDING": "1"], arguments: ["cmux"]).launchSteps,
                      AppEnvironment.current(["CMUX_NEXT_SHOWCASE": "1"], arguments: ["cmux"]).launchSteps,
                      AppEnvironment.current(["CMUX_NEXT_NO_ACTIVATE": "1"], arguments: ["cmux"]).launchSteps] {
            _ = await launch.run(steps, isFirstRun: true, defaults: profile)
        }
        #expect(launch.onboardings == 0)
        #expect(!profile.bool(forKey: FirstRunOnboarding.shownKey), "a capture or no-activate launch leaves the install's onboarding for later")
        // `--onboarding` still opts in even under `CMUX_NEXT_NO_ACTIVATE=1`.
        #expect(AppEnvironment.current(["CMUX_NEXT_NO_ACTIVATE": "1"], arguments: ["cmux", "--onboarding"]).launchSteps == .firstRun)
        // `--immersive-onboarding` shows it on any launch, still as the only onboarding.
        _ = await launch.run(.standard, isFirstRun: false, forced: true, defaults: profile)
        #expect(launch.onboardings == 1 && launch.windows.isEmpty)
        // `--onboarding` shows it once, then reports its first-run windows follow.
        let optedIn = try defaults()
        #expect(await launch.run(.firstRun, isFirstRun: true, defaults: optedIn))
        #expect(launch.onboardings == 2 && launch.windows.isEmpty)
    }

    /// Nothing reopens the old sheet: its step is refused as a tool window wherever it is asked for.
    @Test func theOldSheetNeverOpensAsAToolWindow() {
        let launch = Launch()
        launch.presenter.show(step: .makeItYours)
        #expect(launch.windows.isEmpty && launch.presenter.controller == nil)
    }

    /// Resetting all settings leaves the first-run onboarding flags untouched and never reopens the old sheet.
    @Test func resettingAllSettingsDoesNotReopenOnboardingOrOldSheet() async throws {
        let profile = try defaults()
        let launch = Launch()
        let plain = AppEnvironment.current([:], arguments: ["cmux"]).launchSteps
        _ = await launch.run(plain, isFirstRun: true, defaults: profile)
        #expect(launch.onboardings == 1 && launch.windows.isEmpty)

        let dir = FileManager.default.temporaryDirectory.appending(path: "cnc-reset-onb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "cmux.json")
        try Data(#"{"appearance":{"density":"compact"}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []),
                                          design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        await settings.reload()
        try await settings.resetAllSettings(by: .user)
        await settings.reload()

        _ = await launch.run(plain, isFirstRun: true, defaults: profile)
        #expect(launch.onboardings == 1 && launch.windows.isEmpty, "resetting settings does not re-trigger onboarding or the old sheet")
    }
}
