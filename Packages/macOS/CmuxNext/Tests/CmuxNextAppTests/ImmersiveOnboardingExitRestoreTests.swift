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

    // Review of #77124 and #77011: the exit put an external display's window onto the pointer's display, left
    // native full screen off, wrote back stale snapshots, left a moved browser window where the walk put it,
    // could move the wrong window, and re-selected over the person's later choice.

    @Test func aWindowOnAnExternalDisplayGoesBackThereNotOntoThePointersDisplay() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let external = CGRect(x: 1512, y: -200, width: 3008, height: 1692)
        let onExternal = CGRect(x: 1700, y: 100, width: 2400, height: 1300)
        #expect(ImmersiveWindowHome.frame(saved: onExternal, displays: [laptop, external]) == onExternal, "own display, own frame, not shrunk")
        #expect(ImmersiveWindowHome.frame(saved: onExternal, displays: [laptop]) == nil, "its display is gone: the caller fits it")
        let onLaptop = CGRect(x: 40, y: 60, width: 1200, height: 800)
        #expect(ImmersiveWindowHome.frame(saved: onLaptop, displays: [laptop, external]) == onLaptop)
    }

    @Test func aWindowTheWalkTookOutOfFullScreenGoesBackIntoIt() {
        #expect(ImmersiveWindowHome.reentersFullScreen(wasFullScreen: true, isFullScreen: false))
        #expect(!ImmersiveWindowHome.reentersFullScreen(wasFullScreen: true, isFullScreen: true), "already there")
        #expect(!ImmersiveWindowHome.reentersFullScreen(wasFullScreen: false, isFullScreen: false))
        #expect(!ImmersiveWindowHome.reentersFullScreen(wasFullScreen: nil, isFullScreen: false), "never locked")
    }

    @Test func aStaleOrUnversionedSnapshotIsDroppedNotWrittenBackOverNewerSettings() async throws {
        let settings = try await makeSettings()
        let paths = SettingsController.pathsWritten(by: ImmersiveDemoContent.tourDemoResetPaths)
        let snapshot = try await settings.fileValues(at: paths)
        let now = Date()

        let old = freshDefaults()
        #expect(ImmersiveTourSettingsStore(defaults: old).keep(snapshot, now: now.addingTimeInterval(-ImmersiveTourSettingsStore.maxAge - 60)))
        #expect(!(await ImmersiveTourSettingsStore(defaults: old).restorePending(into: settings, now: now)), "too old to put back")
        #expect(old.data(forKey: ImmersiveTourSettingsStore.key) == nil, "and dropped")

        let legacy = freshDefaults()
        legacy.set(try snapshot.stored(), forKey: ImmersiveTourSettingsStore.key) // no saved time or format recorded
        #expect(ImmersiveTourSettingsStore(defaults: legacy).pending(now: now) == nil)
        #expect(legacy.data(forKey: ImmersiveTourSettingsStore.key) == nil)

        let fresh = freshDefaults()
        #expect(ImmersiveTourSettingsStore(defaults: fresh).keep(snapshot, now: now.addingTimeInterval(-60)))
        #expect(ImmersiveTourSettingsStore(defaults: fresh).pending(now: now) == snapshot, "a walk cut short minutes ago still comes back")
    }

    @Test func theHandoffMovesOnlyTheWindowItSawAndRemembersItToMoveBack() {
        let positions: [CGPoint?] = [CGPoint(x: 0, y: 0), nil, CGPoint(x: 500, y: 300)]
        #expect(HandoffPlacementMath.windowIndex(at: CGPoint(x: 501, y: 299), in: positions) == 2)
        #expect(HandoffPlacementMath.windowIndex(at: CGPoint(x: 900, y: 900), in: positions) == nil, "no fallback to another window")
        let moved = HandoffMovedWindow(pid: 42, from: CGPoint(x: 2000, y: 100), to: CGPoint(x: 400, y: 200))
        #expect(HandoffWindowMover.Outcome.moved(moved).value == .moved)
        #expect(HandoffWindowMover.Outcome.moved(moved) != .placed(.moved), "the move is kept so it can be undone")
    }

    @Test func aLaterChoiceOfThePersonsIsNotUndone() {
        let prior = ImmersivePriorSelection([(window: "win-main", workspace: "ws-leo")], launchMade: nil)
        let migrated: Set<String> = ["ws-imported"]
        let from: (String?) -> Bool = { $0.map(migrated.contains) ?? false }
        #expect(prior.reselections(now: [(window: "win-main", workspace: "ws-imported")], exists: { _ in true }, from: from).map(\.workspace) == ["ws-leo"],
                "the migration moved it: back to the person's own")
        #expect(prior.reselections(now: [(window: "win-main", workspace: "ws-picked-later")], exists: { _ in true }, from: from).isEmpty,
                "the person picked another since: left as is")
    }
}
