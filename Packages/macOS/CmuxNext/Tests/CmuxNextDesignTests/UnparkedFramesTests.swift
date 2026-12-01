import CoreGraphics
import CmuxNextDesign
import Testing

/// A parked side copy (`cmux app try`) the person reopens: its windows leave the park display for their screen
/// (`WindowPlacement.unparkedFrames`). AppKit points: the person's 1440x900 screen at the origin, the park display
/// below and right of it.
@Suite struct UnparkedFramesTests {
    static let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
    static let parked = CGRect(x: 1440, y: -900, width: 1440, height: 900)

    /// One window moves, keeps its size and is centered on the person's screen.
    @Test func aParkedWindowIsCenteredOnThePersonsScreen() {
        let frames = WindowPlacement.unparkedFrames([CGRect(x: 1610, y: -810, width: 1100, height: 720)], parked: Self.parked, visible: Self.visible)
        #expect(frames == [CGRect(x: 170, y: 78, width: 1100, height: 720)])
    }

    /// Two parked windows cascade by one step; a window already on the person's screen stays where it is.
    @Test func parkedWindowsCascadeAndOthersStay() {
        let shown = CGRect(x: 100, y: 100, width: 500, height: 400)
        let frames = WindowPlacement.unparkedFrames([CGRect(x: 1610, y: -810, width: 1100, height: 720), shown,
                                                     CGRect(x: 1840, y: -810, width: 640, height: 720)],
                                                    parked: Self.parked, visible: Self.visible)
        #expect(frames == [CGRect(x: 170, y: 78, width: 1100, height: 720), nil, CGRect(x: 424, y: 54, width: 640, height: 720)])
    }

    /// A window larger than the person's screen shrinks to its visible frame.
    @Test func aWindowLargerThanTheScreenShrinksToFit() {
        let frames = WindowPlacement.unparkedFrames([CGRect(x: 1440, y: -900, width: 1440, height: 900)], parked: Self.parked, visible: Self.visible)
        #expect(frames == [CGRect(x: 0, y: 0, width: 1440, height: 875)])
    }

    /// A test screen the person sees (index 0 in a screenshot launch) hides nothing: no window moves.
    @Test func nothingMovesWhenTheTestScreenIsThePersonsScreen() {
        let frames = WindowPlacement.unparkedFrames([CGRect(x: 170, y: 78, width: 1100, height: 720)],
                                                    parked: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: Self.visible)
        #expect(frames == [nil])
    }

    /// Only the park display counts as parked: a real screen used as a launch's test screen never unparks.
    @Test func onlyTheParkDisplayIsParked() {
        #expect(WindowPlacement.isParkDisplay("cmux parked windows"))
        #expect(!WindowPlacement.isParkDisplay("Studio Display XDR"))
        #expect(!WindowPlacement.isParkDisplay("Built-in Retina Display"))
    }
}
