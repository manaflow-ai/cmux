import CoreGraphics
import CmuxNextDesign
import Testing

/// #25568, #74725: a restored window comes back on the display it was on, wherever that display
/// sits in today's arrangement, and is moved onto a screen when its display is gone or it hangs off
/// every screen (`WindowPlacement.restoredFrame`). Screens are AppKit points, bottom-left origin,
/// main first; each is mocked as (display id, frame, visible frame).
@MainActor @Suite struct RestoredWindowPlacementTests {
    typealias Screen = WindowPlacement.RestoreScreen

    /// A 1440x900 built-in display (menu bar 25 pt, no Dock) and a 1920x1080 display to its right.
    static let builtIn: Screen = (id: "built-in", frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                  visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
    static let external: Screen = (id: "external", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                   visible: CGRect(x: 1440, y: 0, width: 1920, height: 1055))

    /// The same external display (same id) somewhere else in the arrangement.
    static func external(at origin: CGPoint) -> Screen {
        (id: "external", frame: CGRect(origin: origin, size: external.frame.size),
         visible: CGRect(origin: origin, size: external.visible.size))
    }

    // MARK: Its display is present, where it was

    @Test func aFrameOnItsConnectedDisplayComesBackExactly() {
        let frame = CGRect(x: 1600, y: 120, width: 1100, height: 720)
        #expect(WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn, Self.external]) == frame)
        #expect(WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                              screens: [Self.builtIn, Self.external]) == frame)
    }

    /// The external display is not the main one: its window still comes back there, not on the main screen.
    @Test func aWindowOnANonMainDisplayComesBackOnIt() {
        let frame = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn, Self.external])
        #expect(placed == frame)
        #expect(Self.external.visible.contains(placed))
    }

    /// Mostly on the external display (which `NSWindow.screen` then records), a little over the built-in one.
    @Test func aFrameSpanningTwoConnectedDisplaysStaysWhereItWas() {
        let frame = CGRect(x: 1000, y: 100, width: 1100, height: 700)
        #expect(WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                              screens: [Self.builtIn, Self.external]) == frame)
    }

    @Test func aRecordWithNoDisplayKeepsAGrabbableFrame() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(WindowPlacement.restoredFrame(frame, display: nil, screens: [Self.builtIn]) == frame)
    }

    // MARK: Its display is present, rearranged (#74725)

    /// The external display was dragged from the right of the built-in one to above it: the window
    /// moves with it and keeps its place on it.
    @Test func aWindowMovesWithItsDisplayWhenTheDisplayIsRearranged() {
        let frame = CGRect(x: 1600, y: 120, width: 1100, height: 720)
        let above = Self.external(at: CGPoint(x: -240, y: 900))
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn, above])
        #expect(placed == CGRect(x: -80, y: 1020, width: 1100, height: 720))
        #expect(above.visible.contains(placed))
    }

    /// Moved to the left of the built-in display: the saved frame overlaps no screen now, and the
    /// window still keeps its place on its display.
    @Test func aWindowKeepsItsPlaceWhenItsDisplayMovesToTheOtherSide() {
        let frame = CGRect(x: 1600, y: 120, width: 1100, height: 720)
        let left = Self.external(at: CGPoint(x: -1920, y: 0))
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn, left])
        #expect(placed == CGRect(x: -1760, y: 120, width: 1100, height: 720))
    }

    /// #74725 (the report): saved while the external display was the main one (origin 0,0); now the
    /// built-in display is main and the external sits above it. The saved global frame lies over the
    /// built-in display: it must come back on the external one, not on the default screen.
    @Test func aWindowReturnsToItsDisplayWhenTheMainDisplayChanged() {
        let savedDisplay = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let above = Self.external(at: CGPoint(x: -240, y: 900))
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: savedDisplay,
                                                   screens: [Self.builtIn, above])
        #expect(placed == above.visible)
        // A record from an older build (no display frame): still on its own display, moved inside it.
        let older = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn, above])
        #expect(above.visible.contains(older))
        #expect(older.size == frame.size)
    }

    /// Its title bar was above the display's visible top (saved under the menu bar): rearranged, it
    /// still comes back inside its display, moved down until the title bar shows.
    @Test func aRearrangedWindowStaysInsideItsDisplay() {
        let frame = CGRect(x: 1500, y: 300, width: 1800, height: 900)
        let above = Self.external(at: CGPoint(x: -240, y: 900))
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn, above])
        #expect(placed == CGRect(x: -180, y: 1055, width: 1800, height: 900))
        #expect(above.visible.contains(placed))
    }

    // MARK: Its display is gone

    /// The external display was unplugged: its window lands on the built-in one, whole.
    @Test func aWindowWhoseDisplayIsGoneMovesWhollyOntoAConnectedScreen() {
        // Mostly on the old external display, its left 200 pt over the built-in one.
        let frame = CGRect(x: 1240, y: 100, width: 1100, height: 700)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn])
        #expect(placed == CGRect(x: 340, y: 100, width: 1100, height: 700))
        #expect(Self.builtIn.visible.contains(placed))
    }

    @Test func aWindowWhoseDisplayIsGoneAndNoScreenShowsIsCenteredOnTheMainScreen() {
        let frame = CGRect(x: 2000, y: 100, width: 1100, height: 700)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", displayFrame: Self.external.frame,
                                                   screens: [Self.builtIn])
        #expect(placed == CGRect(x: 170, y: 87.5, width: 1100, height: 700))
    }

    /// A window saved larger than the screen it comes back on is shrunk to fit.
    @Test func aWindowLargerThanTheScreenItLandsOnIsShrunkToFit() {
        let frame = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let placed = WindowPlacement.restoredFrame(frame, display: "external", screens: [Self.builtIn])
        #expect(placed == Self.builtIn.visible)
    }

    // MARK: Off screen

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
}
