import AppKit
import CmuxWindowing
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
struct AppDelegateOversizedFrameRestoreTests {
    @Test
    func sameDisplaySavedFrameCutOffPastLeftEdgeIsFittedToVisibleFrame() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_512, height: 944)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: visible
        )
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(CGRect(x: -240, y: 120, width: 900, height: 700)),
            display: SessionDisplaySnapshot(
                displayID: 1,
                stableID: "uuid:BUILTIN",
                frame: SessionRectSnapshot(display.frame),
                visibleFrame: SessionRectSnapshot(visible)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        ))

        #expect(restored == CGRect(x: 0, y: 120, width: 900, height: 700))
        #expect(visible.contains(restored))
    }

    @Test
    func replacementDisplayPreservesAlreadyVisibleSavedFrameCoordinates() throws {
        let builtInDisplay = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_512, height: 944)
        )
        let replacementDisplay = AppDelegate.SessionDisplayGeometry(
            displayID: 3,
            stableID: "uuid:NEW-EXTERNAL",
            frame: CGRect(x: 1_512, y: 0, width: 2_560, height: 1_440),
            visibleFrame: CGRect(x: 1_512, y: 0, width: 2_560, height: 1_415)
        )
        let savedFrame = CGRect(x: 1_700, y: 100, width: 900, height: 700)
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(savedFrame),
            display: SessionDisplaySnapshot(
                displayID: 2,
                stableID: "uuid:OLD-EXTERNAL",
                frame: SessionRectSnapshot(replacementDisplay.frame),
                visibleFrame: SessionRectSnapshot(replacementDisplay.visibleFrame)
            ),
            availableDisplays: [builtInDisplay, replacementDisplay],
            fallbackDisplay: builtInDisplay
        ))

        #expect(restored == savedFrame)
        #expect(replacementDisplay.visibleFrame.contains(restored))
    }

    @Test
    func oversizedSavedFrameClampsToItsDisplay() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_512, height: 944)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: visible
        )
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(CGRect(x: 4, y: 4, width: 13_375, height: 889)),
            display: SessionDisplaySnapshot(
                displayID: 1,
                stableID: "uuid:BUILTIN",
                frame: SessionRectSnapshot(display.frame),
                visibleFrame: SessionRectSnapshot(visible)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        ))
        #expect(restored.width <= visible.width)
        #expect(restored.height <= visible.height)
        #expect(visible.contains(restored))
    }

    @Test
    func displaySpanningSavedFrameIsPreserved() throws {
        let builtIn = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_512, height: 944)
        )
        let external = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            stableID: "uuid:EXTERNAL",
            frame: CGRect(x: 1_512, y: 0, width: 1_920, height: 1_080),
            visibleFrame: CGRect(x: 1_512, y: 0, width: 1_920, height: 1_055)
        )
        let spanning = CGRect(x: 500, y: 100, width: 2_500, height: 700)
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(spanning),
            display: SessionDisplaySnapshot(
                displayID: 1,
                stableID: "uuid:BUILTIN",
                frame: SessionRectSnapshot(builtIn.frame),
                visibleFrame: SessionRectSnapshot(builtIn.visibleFrame)
            ),
            availableDisplays: [builtIn, external],
            fallbackDisplay: builtIn
        ))
        #expect(restored == spanning)
    }

    @Test
    func fullPhysicalDisplayHeightIsFittedToVisibleFrame() throws {
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            stableID: "uuid:BUILTIN",
            frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_512, height: 944)
        )
        let saved = CGRect(x: 0, y: 0, width: 1_200, height: 982)

        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(saved),
            display: SessionDisplaySnapshot(
                displayID: 1,
                stableID: "uuid:BUILTIN",
                frame: SessionRectSnapshot(display.frame),
                visibleFrame: SessionRectSnapshot(display.visibleFrame)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        ))

        #expect(restored == CGRect(x: 0, y: 0, width: 1_200, height: 944))
        #expect(display.visibleFrame.contains(restored))
    }

    @Test
    func unchangedDisplayStillFitsSavedFrameToItsVisibleFrame() throws {
        let visible = CGRect(x: 0, y: 0, width: 2_560, height: 1_410)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            frame: CGRect(x: 0, y: 0, width: 2_560, height: 1_440),
            visibleFrame: visible
        )
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(x: 1_303, y: -90, width: 1_280, height: 1_410),
            display: SessionDisplaySnapshot(
                displayID: 2,
                frame: SessionRectSnapshot(display.frame),
                visibleFrame: SessionRectSnapshot(visible)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        ))

        #expect(restored == CGRect(x: 1_280, y: 0, width: 1_280, height: 1_410))
        #expect(visible.contains(restored))
    }

    @Test
    func changedVisibleFrameFitsOtherwiseAccessibleSavedFrame() throws {
        let visible = CGRect(x: 0, y: 40, width: 2_560, height: 1_360)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            frame: CGRect(x: 0, y: 0, width: 2_560, height: 1_440),
            visibleFrame: visible
        )
        let restored = try #require(AppDelegate.resolvedWindowFrame(
            from: SessionRectSnapshot(x: 1_100, y: -20, width: 1_280, height: 1_000),
            display: SessionDisplaySnapshot(
                displayID: 2,
                frame: SessionRectSnapshot(display.frame),
                visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 2_560, height: 1_410)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        ))

        #expect(restored == CGRect(x: 1_100, y: 40, width: 1_280, height: 1_000))
        #expect(visible.contains(restored))
    }

    @Test
    func runtimeCapKeepsAnIntersectingLeftEdgeFrameReachable() {
        let display = CGRect(x: 0, y: 0, width: 1_512, height: 982)
        let runaway = CGRect(x: -12_000, y: 120, width: 12_400, height: 700)

        let capped = CmuxMainWindow.frameByCappingOversizedDimensions(
            runaway,
            displayFrames: [(frame: display, visibleFrame: display)]
        )

        #expect(capped.width == display.width)
        #expect(CmuxMainWindow.isTitlebarReachable(frame: capped, visibleFrame: display))
    }

    @Test
    func runtimeCapKeepsAnIntersectingBottomEdgeFrameReachable() {
        let display = CGRect(x: 0, y: 0, width: 1_512, height: 982)
        let runaway = CGRect(x: 100, y: -9_000, width: 900, height: 9_500)

        let capped = CmuxMainWindow.frameByCappingOversizedDimensions(
            runaway,
            displayFrames: [(frame: display, visibleFrame: display)]
        )

        #expect(capped.height == display.height)
        #expect(CmuxMainWindow.isTitlebarReachable(frame: capped, visibleFrame: display))
    }

    @Test
    func runtimeCapKeepsTheTitlebarBelowTheMenuBar() {
        let physical = CGRect(x: 0, y: 0, width: 1_512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1_512, height: 944)
        let runaway = CGRect(x: 100, y: 500, width: 900, height: 9_500)

        let capped = CmuxMainWindow.frameByCappingOversizedDimensions(
            runaway,
            displayFrames: [(frame: physical, visibleFrame: visible)]
        )

        #expect(capped.height == visible.height)
        #expect(capped.maxY <= visible.maxY)
        #expect(visible.contains(capped))
        #expect(CmuxMainWindow.isTitlebarReachable(frame: capped, visibleFrame: visible))
    }

    /// A window that lived on a 2560x1440 display left of the laptop, after
    /// that display is unplugged. The cap used to leave exactly 60pt on screen
    /// at the physical display height (-1740, 0, 1800, 1169), with the titlebar
    /// under the menu bar, and the non-movable window could not be recovered.
    @Test
    func runtimeCapPutsAFrameFromAnUnpluggedLeftDisplayFullyOnScreen() {
        let physical = CGRect(x: 0, y: 0, width: 1_800, height: 1_169)
        let visible = CGRect(x: 0, y: 0, width: 1_800, height: 1_131)
        let formerExternal = CGRect(x: -2_560, y: 0, width: 2_560, height: 1_440)

        let capped = CmuxMainWindow.frameByCappingOversizedDimensions(
            formerExternal,
            displayFrames: [(frame: physical, visibleFrame: visible)]
        )

        #expect(capped == visible)
        #expect(CmuxMainWindow.isTitlebarReachable(frame: capped, visibleFrame: visible))
    }

    @Test
    func runtimeCapPreservesLegitimatePartialAndSpanningFrames() {
        let displays = [
            (
                frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
                visibleFrame: CGRect(x: 0, y: 0, width: 1_512, height: 982)
            ),
            (
                frame: CGRect(x: 1_512, y: 0, width: 1_920, height: 1_080),
                visibleFrame: CGRect(x: 1_512, y: 0, width: 1_920, height: 1_080)
            ),
        ]
        let partial = CGRect(x: -300, y: 120, width: 900, height: 700)
        let spanning = CGRect(x: 1_000, y: 100, width: 2_000, height: 700)

        #expect(CmuxMainWindow.frameByCappingOversizedDimensions(
            partial,
            displayFrames: displays
        ) == partial)
        #expect(CmuxMainWindow.frameByCappingOversizedDimensions(
            spanning,
            displayFrames: displays
        ) == spanning)
    }
}
