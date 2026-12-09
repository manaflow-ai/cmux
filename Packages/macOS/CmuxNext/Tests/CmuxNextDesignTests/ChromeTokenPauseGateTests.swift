import AppKit
import CmuxNextCompat
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

/// Verifies that `ChromeTokenPauseGate` stops chrome-token observation tasks while parked,
/// skips redundant resume work when nothing changed, and syncs once on unpark when a chrome
/// setting (including `groupWallpaperTint`) or tunable changed while parked; and that
/// `HiddenChromeDeferral` defers only while hidden.
@MainActor @Suite(.serialized) struct ChromeTokenPauseGateTests {
    @Test func pauseGateSkipsUnchangedResumeAndResyncsAfterChromeTokenOrTunableChange() {
        let design = DesignSettings.shared
        let savedDensity = design.densityTokens
        let savedStyle = design.chromeStyle
        let savedSide = design.sidebarSide
        let savedWallpaperTint = design.groupWallpaperTint
        defer {
            design.densityTokens = savedDensity
            design.chromeStyle = savedStyle
            design.sidebarSide = savedSide
            design.groupWallpaperTint = savedWallpaperTint
            TunableStore.shared.set(ChromeTunables.nativeRowTools.key, nil)
        }

        let gate = ChromeTokenPauseGate()
        var startedCount = 0
        var resumeChangedCount = 0
        let makeTask: () -> [OwnedTask] = {
            startedCount += 1
            return [Task<Void, Never> {}.owned()]
        }

        gate.start(makeTask)
        #expect(startedCount == 1)
        #expect(!gate.isPaused)

        // Pause, make no chrome changes, resume: onResumeChanged must NOT run, tasks restart once.
        gate.setPaused(true, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        #expect(gate.isPaused)
        gate.start(makeTask) // no-op while paused
        #expect(startedCount == 1)

        gate.setPaused(false, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        #expect(!gate.isPaused)
        #expect(resumeChangedCount == 0)
        #expect(startedCount == 2)

        // Pause, change densityTokens + chromeStyle + sidebarSide + groupWallpaperTint while parked: syncs once.
        gate.setPaused(true, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        let epochBefore = design.chromeTokenEpoch
        design.densityTokens = savedDensity == .compact ? DensityPreset.comfortable.tokens : .compact
        design.chromeStyle = savedStyle == .flat ? .shell : .flat
        design.sidebarSide = savedSide == .left ? .right : .left
        design.groupWallpaperTint = savedWallpaperTint == nil ? WallpaperTint(red: 0.2, green: 0.4, blue: 0.8) : nil
        #expect(design.chromeTokenEpoch == epochBefore &+ 4)

        gate.setPaused(false, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        #expect(resumeChangedCount == 1)
        #expect(startedCount == 3)

        // Pause, flip a Debug Settings tunable while parked, resume: syncs once via untrackedRevision.
        if !TunableStore.shared.isActive { TunableStore.shared.activate(file: nil) }
        TunableStore.shared.register([ChromeTunables.nativeRowTools.descriptor])
        gate.setPaused(true, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        TunableStore.shared.set(ChromeTunables.nativeRowTools.key, .bool(!ChromeTunables.nativeRowTools.value))
        gate.setPaused(false, onResumeChanged: { resumeChangedCount += 1 }, start: makeTask)
        #expect(resumeChangedCount == 2)
        #expect(startedCount == 4)
    }

    @Test func hiddenChromeDeferralRunsWhenVisibleAndDefersUntilFlushedWhenHidden() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let child = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        parent.addSubview(child)

        var deferral = HiddenChromeDeferral()
        var themeRuns = 0
        var zoomRuns = 0

        // Visible (even without a window, as in unit tests): runs immediately.
        deferral.runOrDefer(in: child, bit: 1) { themeRuns += 1 }
        #expect(themeRuns == 1)

        // Hidden ancestor: defers both bits until flushed.
        parent.isHidden = true
        deferral.runOrDefer(in: child, bit: 1) { themeRuns += 1 }
        deferral.runOrDefer(in: child, bit: 2) { zoomRuns += 1 }
        #expect(themeRuns == 1 && zoomRuns == 0)

        // Clearing bit 1 (e.g. viewDidUnhide already called applyTheme) drops bit 1 without double-running.
        deferral.clear(bit: 1)
        deferral.flush(bit: 1) { themeRuns += 1 }
        deferral.flush(bit: 2) { zoomRuns += 1 }
        deferral.flush(bit: 2) { zoomRuns += 1 } // idempotent second flush
        #expect(themeRuns == 1 && zoomRuns == 1)
    }
}
