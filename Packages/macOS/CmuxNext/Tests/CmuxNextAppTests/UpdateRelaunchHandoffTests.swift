import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
@testable import CmuxNextUpdater
import Testing

/// Restart to Update (incident 2026-10-20, #22919): the windows left the screen at the click, and a
/// click whose install never reached the installer kept them invisible for 7 s. They now leave when
/// Sparkle commits to the relaunch. Review of #22919 at c0756ab, finding 2: that hook also runs for
/// an install nobody clicked (Sparkle's automatic driver, the relaunch behind the person's app), whose
/// failures bring nothing back, so only a relaunch the person asked for hides the windows, and a
/// relaunch behind that does not quit brings them back.
@MainActor @Suite(.serialized) struct UpdateRelaunchHandoffTests {
    private static func updater() -> UpdaterService {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.relaunch-handoff", shortVersion: "1.0.0",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let defaults = UserDefaults(testSuiteName: "UpdateRelaunchHandoffTests.\(UUID().uuidString)")!
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        updater.frontmost = { UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "com.cmuxterm.app.debug.relaunch-handoff") }
        return updater
    }

    @Test func aClickedInstallHidesTheWindowsWhenSparkleCommitsToTheRelaunch() {
        let updater = Self.updater()
        var relaunches = 0, hides = 0
        updater.willRelaunch = { relaunches += 1 }
        updater.hidesForRelaunch = { hides += 1 }
        updater.automaticInstallInFlight = false
        updater.updaterWillRelaunchApplication()
        #expect(relaunches == 1)
        #expect(hides == 1, "the relaunch the person clicked for left the windows on screen")
    }

    @Test func anInstallNobodyClickedNeverHidesTheWindows() {
        let updater = Self.updater()
        var relaunches = 0, hides = 0
        updater.willRelaunch = { relaunches += 1 }
        updater.hidesForRelaunch = { hides += 1 }
        updater.automaticInstallInFlight = true
        updater.updaterWillRelaunchApplication()
        #expect(relaunches == 1, "the relaunch still keeps every session")
        #expect(hides == 0, "an automatic install hid the windows, and its failure would never bring them back")
    }

    @Test func aRelaunchBehindThatDoesNotQuitBringsTheWindowsBack() {
        let updater = Self.updater()
        var abandoned = 0
        updater.installAbandoned = { abandoned += 1 }
        updater.automaticInstallInFlight = true
        updater.quitForInstallDeclined()
        #expect(abandoned == 1, "the app kept running after its relaunch-behind quit was declined, with no restore")
        #expect(!updater.automaticInstallInFlight)
    }

    /// Review of #22919 at 0088e20, finding 3: an automatic install that fails after it began to
    /// install brings back any window the relaunch took off the screen.
    @Test func anAutomaticInstallThatFailsBringsTheWindowsBack() {
        let updater = Self.updater()
        updater.announcementsFetch = false
        var abandoned = 0
        updater.installAbandoned = { abandoned += 1 }
        updater.send(.checkRequested)
        for phase: UpdateIndicatorPhase in [.checking, .downloading(.starting), .downloading(.preparing(nil)), .installing] {
            updater.debugIndicatorPhase = phase
            updater.syncFlowPhase()
        }
        updater.automaticInstallInFlight = true
        updater.debugIndicatorPhase = .note(.checkFailed)
        updater.syncFlowPhase()
        #expect(abandoned == 1, "a failed automatic install did not bring the windows back")
        #expect(!updater.automaticInstallInFlight)
    }
    /// Leo, 2026-11-24: "it def percievably changed a lot bc the agent pane blanked". The quit pictured the chats only
    /// from windows on screen, after the handoff had ordered them out, so it found none and dropped every saved page:
    /// the relaunched agent panes had no picture to draw. The pages' save runs while the windows are still on screen,
    /// they leave once it ended, and the quit awaits that same save (``UpdaterService/savedForRelaunch``).
    @Test func thePagesArePicturedBeforeTheWindowsLeave() async {
        _ = NSApplication.shared
        let updater = Self.updater()
        let handoff = UpdateWindowHandoff(unsaved: QuitUnsavedRegistry())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var onScreenAtSave: Bool?
        handoff.savesBeforeLeaving = { onScreenAtSave = window.isVisible }
        handoff.attach(to: updater)
        #expect(handoff.hide())
        let saved = updater.savedForRelaunch
        #expect(saved != nil, "the quit has no relaunch save to await, and would picture windows already off screen")
        await saved?.value
        for _ in 0..<20 where window.isVisible { await Task.yield() }
        #expect(onScreenAtSave == true, "the pages were pictured after their windows left the screen")
        #expect(!window.isVisible, "the windows stayed on screen after the save")
        handoff.restore()
        #expect(updater.savedForRelaunch == nil, "a relaunch that did not happen left its save for the next quit")
    }

    /// ask-ad4a68e740 (Leo, 2026-11-25: the restart closes slowly, "the end to end proess be fast"): the pages are
    /// pictured at the Restart to Update click, while the click's feed read and pre-warm run, and the relaunch uses
    /// that save, so its windows do not wait on screen for a second one.
    @Test func theClickPicturesThePagesSoTheRelaunchUsesThem() async {
        _ = NSApplication.shared
        let updater = Self.updater()
        let handoff = UpdateWindowHandoff(unsaved: QuitUnsavedRegistry())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var saves = 0, paused = 0
        handoff.savesBeforeLeaving = { saves += 1 }
        handoff.pausesPictures = { paused += 1 }
        handoff.attach(to: updater)
        updater.picturesAtClick?()
        #expect(handoff.hide())
        await updater.savedForRelaunch?.value
        for _ in 0..<20 where window.isVisible { await Task.yield() }
        #expect(saves == 1, "the relaunch saved the pages again instead of using the click's save")
        #expect(paused == 1, "the running picture saver kept saving from windows off screen")
        #expect(!window.isVisible)
        handoff.restore()
    }

    /// RFD 0082 path 1: a relaunch beside opens the installed build only once the click's save of the pages on screen
    /// ended, so the new copy reads this launch's pictures and draws them over its panes until its Chromium paints
    /// (it read the last periodic save, or none, when it opened in the same turn: its browser panes came up blank).
    @Test func aRelaunchBesideOpensTheInstalledBuildOnceThePagesAreSaved() async {
        _ = NSApplication.shared
        let updater = Self.updater()
        let handoff = UpdateWindowHandoff(unsaved: QuitUnsavedRegistry())
        let (gate, release) = AsyncStream<Void>.makeStream()
        var paused = 0, opened = 0
        handoff.savesBeforeLeaving = { for await _ in gate { break } }
        handoff.pausesPictures = { paused += 1 }
        handoff.attach(to: updater)
        updater.picturesAtClick?()
        updater.beside.savesBeforeBeside?({ opened += 1 })
        for _ in 0..<20 { await Task.yield() }
        #expect(opened == 0, "the installed build opened before the pages' pictures were saved")
        #expect(paused == 1, "the running picture saver kept writing while the relaunch's save ran")
        #expect(updater.savedForRelaunch != nil, "the quit after the hand-off would save the pages again")
        release.finish()
        await updater.savedForRelaunch?.value
        for _ in 0..<20 where opened == 0 { await Task.yield() }
        #expect(opened == 1)
        handoff.restore()
    }

    /// A relaunch beside with no click before it (`cmux app relaunch`, the bench's simulated update) saves the pages itself.
    @Test func aRelaunchBesideWithNoClickSavesThePagesFirst() async {
        _ = NSApplication.shared
        let updater = Self.updater()
        let handoff = UpdateWindowHandoff(unsaved: QuitUnsavedRegistry())
        let (gate, release) = AsyncStream<Void>.makeStream()
        var saves = 0, opened = 0
        handoff.savesBeforeLeaving = { saves += 1; for await _ in gate { break } }
        handoff.attach(to: updater)
        updater.beside.savesBeforeBeside?({ opened += 1 })
        for _ in 0..<20 { await Task.yield() }
        #expect(saves == 1)
        #expect(opened == 0, "the installed build opened before the pages' pictures were saved")
        release.finish()
        await updater.savedForRelaunch?.value
        for _ in 0..<20 where opened == 0 { await Task.yield() }
        #expect(opened == 1)
        handoff.restore()
    }

    /// With nothing to save the pictures the installed build opens at once.
    @Test func aRelaunchBesideWithNoSaveOpensAtOnce() {
        let updater = Self.updater()
        let handoff = UpdateWindowHandoff(unsaved: QuitUnsavedRegistry())
        handoff.attach(to: updater)
        var opened = 0
        updater.beside.savesBeforeBeside?({ opened += 1 })
        #expect(opened == 1)
    }
}
