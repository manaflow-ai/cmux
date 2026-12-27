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

    /// The snapshot is a file any process of this user can write: only what the tour clears comes back from it.
    @Test func aSnapshotPutsBackOnlyWhatTheTourClears() async throws {
        let settings = try await makeSettings()
        let own = ["appearance", "background"], other = ["computerUse", "mode"], free = ["palette", "pins"]
        let planted = SettingsFileValues(values: [own: "desktop", other: "fullAccess", free: ["x"]], paths: [own, other, free],
                                         presentParents: [["appearance"]])
        let store = ImmersiveTourSettingsStore(defaults: freshDefaults())
        #expect(store.keep(planted))
        #expect(store.pending()?.paths == [own])
        _ = await store.restorePending(into: settings)
        #expect(settings.fileRoot.value(at: other) == nil)
        #expect(settings.fileRoot.value(at: free) == nil)
        #expect(settings.fileRoot.value(at: own) == "desktop")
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
        // A new person's first window is the window a fresh launch opens (WindowPlacement.newWindowSize, centered).
        let fresh = ImmersiveOnboardingController.restoredAppFrame(saved: leo, visible: visible, completed: true, keepsSaved: false)
        #expect(fresh == NSRect(x: 730, y: 376, width: 1100, height: 720))
        // A saved frame larger than the desktop now stays on it.
        let big = NSRect(x: -100, y: 0, width: 4000, height: 3000)
        #expect(ImmersiveOnboardingController.restoredAppFrame(saved: big, visible: visible, completed: true, keepsSaved: true) == visible)
    }

    /// Leo, 2026-12-07, of a new person's first window after the walk: "why is it a square anyways". It used to
    /// fill the visible desktop up to 1920 points wide (a portrait monitor got a tall window) and 1760x1120
    /// beyond; it is now the fresh launch's landscape window on every display, centered, never past the desktop.
    @Test func aNewPersonsFirstWindowIsTheFreshLaunchWindowOnEveryDisplay() {
        let cases: [(display: String, visible: NSRect, frame: NSRect)] = [
            ("MacBook 14-inch", NSRect(x: 0, y: 0, width: 1512, height: 944), NSRect(x: 206, y: 112, width: 1100, height: 720)),
            ("27-inch QHD", NSRect(x: 0, y: 62, width: 2560, height: 1348), NSRect(x: 730, y: 376, width: 1100, height: 720)),
            ("ultrawide", NSRect(x: 0, y: 0, width: 5120, height: 1416), NSRect(x: 2010, y: 348, width: 1100, height: 720)),
            ("portrait 1440x2560", NSRect(x: 2560, y: 0, width: 1440, height: 2536), NSRect(x: 2730, y: 908, width: 1100, height: 720)),
            ("small 1024x768", NSRect(x: 0, y: 0, width: 1024, height: 744), NSRect(x: 0, y: 12, width: 1024, height: 720)),
        ]
        for (display, visible, expected) in cases {
            let frame = ImmersiveOnboardingController.restoredAppFrame(saved: nil, visible: visible, completed: true, keepsSaved: false)
            #expect(frame == expected, "\(display)")
            #expect(frame.width >= frame.height, "\(display): a landscape window")
            #expect(visible.contains(frame), "\(display): on the visible desktop")
            #expect(frame == WindowPlacement.frame(size: WindowPlacement.newWindowSize, parentFrame: nil, visible: visible),
                    "\(display): the fresh launch's own rule")
        }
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
