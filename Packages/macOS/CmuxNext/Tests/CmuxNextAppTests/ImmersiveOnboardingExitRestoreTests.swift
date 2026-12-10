import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextOnboarding
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Exiting the cmux 2.0 immersive walk returns the person's own setup (Leo, 2026-12-07: "i dont see my usual
/// app right now ... it's some weird side copy? after i exited out of the immersive onboarding", then that the
/// onboarding had overwritten his previous background settings and window sizing). His NIGHTLY updated and relaunched mid-walk: the
/// Live Tour had cleared his background (desktop, glass-clear, 0.9) and the in-memory snapshot died with
/// the process, so nothing put it back; the finished walk also sized his window to its own frame and left
/// another workspace showing.
@MainActor
@Suite struct ImmersiveOnboardingExitRestoreTests {
    private static let leoBackground: [String: JSONValue] = [
        "background": .string("desktop"), "backgroundBlur": .string("glass-clear"), "backgroundOpacity": .number(0.9),
    ]

    private func makeSettings() async throws -> SettingsController {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-immersive-exit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        let file: JSONValue = .object(["appearance": .object(Self.leoBackground.merging(["theme": .string("Catppuccin Mocha")]) { $1 })])
        try JSONEncoder().encode(file).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return settings
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "cn-immersive-exit-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func background(_ settings: SettingsController) async throws -> [String: JSONValue] {
        let paths = Self.leoBackground.keys.map { ["appearance", $0] }
        let values = try await settings.fileValues(at: paths)
        return Dictionary(uniqueKeysWithValues: paths.compactMap { path in values.values[path].map { (path[1], $0) } })
    }

    /// The Live Tour's clear, as `readAndResetDemoSettings` writes it: every reset path removed.
    private func clearForTour(_ settings: SettingsController, like snapshot: SettingsFileValues) async throws {
        try await settings.restore(SettingsFileValues(values: [:], paths: snapshot.paths, presentParents: snapshot.presentParents))
    }

    @Test func aWalkCutOffByAnUpdateRelaunchPutsTheBackgroundBackOnTheNextLaunch() async throws {
        let settings = try await makeSettings()
        let defaults = freshDefaults()
        let paths = SettingsController.pathsWritten(by: ImmersiveDemoContent.tourDemoResetPaths)

        // Launch 1: the walk keeps the person's values on disk, then clears them for the demo.
        let snapshot = try await settings.fileValues(at: paths)
        #expect(ImmersiveTourSettingsStore(defaults: defaults).keep(snapshot))
        try await clearForTour(settings, like: snapshot)
        #expect(try await background(settings).isEmpty, "the demo runs on cleared settings")

        // The app updates and relaunches mid-walk: nothing in memory survives. Launch 2's walk reads the
        // cleared values; the waiting snapshot is the person's and is not replaced by them.
        let cleared = try await settings.fileValues(at: paths)
        #expect(!ImmersiveTourSettingsStore(defaults: defaults).keep(cleared))

        // Launch 2's walk ends (or never shows): the person's background is back, and the copy is gone.
        #expect(await ImmersiveTourSettingsStore(defaults: defaults).restorePending(into: settings))
        #expect(try await background(settings) == Self.leoBackground)
        #expect(ImmersiveTourSettingsStore(defaults: defaults).pending() == nil)
        #expect(!(await ImmersiveTourSettingsStore(defaults: defaults).restorePending(into: settings)), "put back once")
    }

    @Test func theKeptSnapshotReadsBackExactly() async throws {
        let snapshot = SettingsFileValues(values: [["appearance", "background"]: .string("desktop"),
                                                   ["appearance", "backgroundOpacity"]: .number(0.9)],
                                          paths: [["appearance", "background"], ["appearance", "backgroundOpacity"], ["appearance", "twoTone"]],
                                          presentParents: [["appearance"]])
        #expect(try SettingsFileValues(stored: snapshot.stored()) == snapshot)
    }

    @Test func anExistingWindowGoesBackToItsOwnFrameWhenTheWalkFinishes() {
        let visible = NSRect(x: 0, y: 62, width: 2560, height: 1348)
        let leo = NSRect(x: 61, y: 114, width: 2439, height: 1150)
        #expect(ImmersiveOnboardingController.restoredAppFrame(saved: leo, visible: visible, completed: true, keepsSaved: true) == leo)
        #expect(ImmersiveOnboardingController.restoredAppFrame(saved: leo, visible: visible, completed: false, keepsSaved: true) == leo)
        #expect(ImmersiveOnboardingController.restoredAppFrame(saved: leo, visible: visible, completed: false, keepsSaved: false) == leo)
        // A new person's first window keeps the walk's own finish: centered at generous proportions here.
        let fresh = ImmersiveOnboardingController.restoredAppFrame(saved: leo, visible: visible, completed: true, keepsSaved: false)
        #expect(fresh == NSRect(x: 400, y: 176, width: 1760, height: 1120))
        // A saved frame larger than the desktop now stays on it.
        let big = NSRect(x: -100, y: 0, width: 4000, height: 3000)
        #expect(ImmersiveOnboardingController.restoredAppFrame(saved: big, visible: visible, completed: true, keepsSaved: true) == visible)
    }

    @Test func eachWindowShowsItsOwnWorkspaceAgainAfterTheWalk() {
        let prior = ImmersivePriorSelection([(window: "win-main", workspace: "ws-leo"), (window: "win-2", workspace: "ws-two"),
                                             (window: "win-new", workspace: "ws-launch-made"), (window: "win-empty", workspace: nil)],
                                            launchMade: "ws-launch-made")
        #expect(prior.windows.map(\.window) == ["win-main", "win-2"], "the launch's own New Tab workspace is not the person's")
        let now: [(window: String, workspace: String?)] = [(window: "win-main", workspace: "ws-tools-lead"), (window: "win-2", workspace: "ws-two"),
                                                           (window: "win-new", workspace: "ws-other")]
        let back = prior.reselections(now: now, exists: { $0 != "ws-closed" })
        #expect(back.map(\.window) == ["win-main"])
        #expect(back.map(\.workspace) == ["ws-leo"])
        // A workspace the person closed meanwhile is not brought back; a closed window is skipped.
        let gone = ImmersivePriorSelection([(window: "win-main", workspace: "ws-closed"), (window: "win-gone", workspace: "ws-leo")], launchMade: nil)
        #expect(gone.reselections(now: now, exists: { $0 != "ws-closed" }).isEmpty)
    }
}
