import CoreGraphics
import CmuxNextDesign
import Testing

/// #25568: a restored window comes back where it was when its display is still connected, and
/// is moved onto a screen when its display is gone or it hangs off every screen
/// (`WindowPlacement.restoredFrame`). Screens are AppKit points, bottom-left origin, main first.
@MainActor @Suite struct RestoredWindowPlacementTests {
    /// A 1440x900 built-in display (menu bar 25 pt, no Dock) and a 1920x1080 display to its right.
    static let builtIn = (id: Optional("built-in"), visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
    static let external = (id: Optional("external"), visible: CGRect(x: 1440, y: 0, width: 1920, height: 1055))

    @Test func aFrameOnItsConnectedDisplayComesBackExactly() {
        let frame = CGRect(x: 1600, y: 120, width: 1100, height: 720)
        #expect(WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn, Self.external]) == frame)
    }

    @Test func aFrameSpanningTwoConnectedDisplaysStaysWhereItWas() {
        let frame = CGRect(x: 1000, y: 100, width: 1100, height: 700)
        #expect(WindowPlacement.restoredFrame(frame, display: "built-in", screens: [Self.builtIn, Self.external]) == frame)
    }

    @Test func aRecordWithNoDisplayKeepsAGrabbableFrame() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(WindowPlacement.restoredFrame(frame, display: nil, screens: [Self.builtIn]) == frame)
    }

    /// The external display was unplugged: its window lands on the built-in one, whole.
    @Test func aWindowWhoseDisplayIsGoneMovesWhollyOntoAConnectedScreen() {
        // Mostly on the old external display, its left 200 pt over the built-in one.
        let frame = CGRect(x: 1240, y: 100, width: 1100, height: 700)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn])
        #expect(placed == CGRect(x: 340, y: 100, width: 1100, height: 700))
        #expect(Self.builtIn.visible.contains(placed))
    }

    @Test func aWindowWhoseDisplayIsGoneAndNoScreenShowsIsCenteredOnTheMainScreen() {
        let frame = CGRect(x: 2000, y: 100, width: 1100, height: 700)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn])
        #expect(placed == CGRect(x: 170, y: 87.5, width: 1100, height: 700))
    }

    /// A window saved larger than the screen it comes back on is shrunk to fit.
    @Test func aWindowLargerThanTheScreenItLandsOnIsShrunkToFit() {
        let frame = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn])
        #expect(placed == Self.builtIn.visible)
    }

    /// Its display is connected, but its title bar is above the top of every screen: it moves
    /// down until the title bar shows.
    @Test func aWindowWhoseTitleBarIsOffScreenMovesBackOn() {
        let frame = CGRect(x: 200, y: 400, width: 800, height: 600)
        let placed = WindowPlacement.restoredFrame(frame, display: "built-in", screens: [Self.builtIn])
        #expect(placed == CGRect(x: 200, y: 275, width: 800, height: 600))
        #expect(WindowPlacement.canGrabTitleBar(of: placed, on: Self.builtIn.visible))
    }

    /// Only a 30 pt sliver of it shows, at a screen's edge (too little to grab): it is moved wholly onto that screen.
    @Test func aWindowWithOnlyASliverOnScreenMovesWhollyOn() {
        let frame = CGRect(x: -770, y: 100, width: 800, height: 600)
        let placed = WindowPlacement.restoredFrame(frame, display: "built-in", screens: [Self.builtIn])
        #expect(placed == CGRect(x: 0, y: 100, width: 800, height: 600))
    }

    @Test func aWindowOffEveryScreenIsCenteredOnItsSavedDisplay() {
        let frame = CGRect(x: -5000, y: 3000, width: 800, height: 600)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn, Self.external])
        #expect(placed == CGRect(x: 2000, y: 227.5, width: 800, height: 600))
    }

    @Test func withNoScreenTheFrameIsKept() {
        let frame = CGRect(x: -5000, y: 3000, width: 800, height: 600)
        #expect(WindowPlacement.restoredFrame(frame, display: "external", screens: []) == frame)
    }

    @Test func screenIndexPicksLargestOverlapOrNearestCenterForOrderedOutWindows() {
        let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 1600, y: 120, width: 1100, height: 720), in: displays) == 1)
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 100, y: 100, width: 900, height: 700), in: displays) == 0)
        // Spanning: 700 pt on display 1 vs 300 pt on display 0 -> display 1.
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 1140, y: 100, width: 1000, height: 700), in: displays) == 1)
        // Completely off-screen to the right -> nearest display is display 1.
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 5000, y: 200, width: 800, height: 600), in: displays) == 1)
        // Edge-overhanging by 1 pt onto adjacent display still picks the display holding the window.
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 161, y: 0, width: 1280, height: 900), in: displays) == 0)
        #expect(WindowPlacementFallback.screenIndex(for: CGRect(x: 100, y: 100, width: 800, height: 600), in: []) == nil)
    }

    @Test func constrainScreenIndexPrefersTitleBarOnVerticallyStackedDisplays() {
        let lower = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let upper = CGRect(x: 0, y: 1117, width: 2560, height: 1440)
        // Title bar sits on upper display (maxY = 1300), while 70% of body sits on lower display.
        let spanning = CGRect(x: 200, y: 500, width: 1000, height: 800)
        #expect(WindowPlacementFallback.constrainScreenIndex(for: spanning, in: [lower, upper]) == 1)
    }

    @Test func updateRelaunchDoesNotForceDevBuildToBuiltInDisplay() {
        #expect(LaunchDisplay.parse(nil, isDevBuild: true, isUpdateRelaunch: false) == .builtIn)
        #expect(LaunchDisplay.parse(nil, isDevBuild: true, isUpdateRelaunch: true) == nil)
        #expect(LaunchDisplay.parse("", isDevBuild: true, isUpdateRelaunch: true) == nil)
        #expect(LaunchDisplay.parse("builtin", isDevBuild: true, isUpdateRelaunch: true) == .builtIn)
        #expect(LaunchDisplay.parse("off", isDevBuild: true, isUpdateRelaunch: false) == nil)
    }

    @Test func deferredRestoreNeverYanksLaunchWindowAfterUserMoveOrSavedOpen() {
        let screens = [Self.builtIn.visible, Self.external.visible]
        let saved = CGRect(x: 1600, y: 120, width: 1100, height: 720)
        let dragged = CGRect(x: 1750, y: 180, width: 1100, height: 720)
        let staleDaemon = CGRect(x: 1580, y: 100, width: 1100, height: 720)
        let centered = CGRect(x: 170, y: 80, width: 1100, height: 720)
        let onBuiltIn = CGRect(x: 100, y: 80, width: 900, height: 600)

        // User dragged the launch window before deferred restore finished: never yank it back.
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: dragged, initialFrame: saved, targetFrame: saved,
            openedWithSavedFrame: true, movedByUser: true, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Even if the user dragged a cold-launch default window before the daemon replied.
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: dragged, initialFrame: centered, targetFrame: saved,
            openedWithSavedFrame: false, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Mid live-resize: never snap back while the user holds a window edge.
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: saved, initialFrame: saved, targetFrame: staleDaemon,
            openedWithSavedFrame: false, movedByUser: false, inLiveResize: true,
            launchDisplayVisible: nil, screens: screens))
        // Already opened at a grabbable saved frame for the same window: ignore minor daemon drift.
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: saved, initialFrame: saved, targetFrame: staleDaemon,
            openedWithSavedFrame: true, openedWindowID: "w1", adoptedWindowID: "w1",
            movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Adopted a DIFFERENT window (e.g. W1 closed, W2 promoted) while untouched: apply W2's saved frame.
        #expect(LaunchWindowFrameGuard.shouldReposition(
            currentFrame: saved, initialFrame: saved, targetFrame: staleDaemon,
            openedWithSavedFrame: true, openedWindowID: "w1", adoptedWindowID: "w2",
            movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Cold launch with default frame and untouched by user: adopt the daemon's saved frame.
        #expect(LaunchWindowFrameGuard.shouldReposition(
            currentFrame: centered, initialFrame: centered, targetFrame: saved,
            openedWithSavedFrame: false, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Untouched saved frame that ended up off every screen: still allow moving it back on screen.
        #expect(LaunchWindowFrameGuard.shouldReposition(
            currentFrame: CGRect(x: -5000, y: 3000, width: 800, height: 600),
            initialFrame: CGRect(x: -5000, y: 3000, width: 800, height: 600),
            targetFrame: saved,
            openedWithSavedFrame: true, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, screens: screens))
        // Disconnected display with a 200pt overhang onto built-in: pull wholly onto built-in if untouched.
        #expect(LaunchWindowFrameGuard.shouldReposition(
            currentFrame: CGRect(x: 1240, y: 100, width: 1100, height: 700),
            initialFrame: CGRect(x: 1240, y: 100, width: 1100, height: 700),
            targetFrame: CGRect(x: 340, y: 100, width: 1100, height: 700),
            openedWithSavedFrame: true, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: nil, savedDisplayDisconnected: true, screens: [Self.builtIn.visible]))
        // LaunchDisplay override: if already on the launch display, don't jump; if on another display and untouched, move; never if user dragged.
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: onBuiltIn, initialFrame: onBuiltIn, targetFrame: centered,
            openedWithSavedFrame: true, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: Self.builtIn.visible, screens: screens))
        #expect(LaunchWindowFrameGuard.shouldReposition(
            currentFrame: saved, initialFrame: saved, targetFrame: centered,
            openedWithSavedFrame: true, movedByUser: false, inLiveResize: false,
            launchDisplayVisible: Self.builtIn.visible, screens: screens))
        #expect(!LaunchWindowFrameGuard.shouldReposition(
            currentFrame: dragged, initialFrame: saved, targetFrame: centered,
            openedWithSavedFrame: true, movedByUser: true, inLiveResize: false,
            launchDisplayVisible: Self.builtIn.visible, screens: screens))
    }
}
