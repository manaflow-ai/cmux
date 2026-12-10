#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces list gives a touch on New Workspace's + to the + (on iOS 26.5 the row under it
/// took it): only on its round shape, so the corners of its square stay the row's; while it is
/// open, everywhere (a tap outside closes it).
struct FloatingControlAreaTests {
    let plus = FloatingControlArea(frame: CGRect(x: 326, y: 723, width: 56, height: 56), cornerRadius: 28)

    @Test func theRoundPlusTakesItsShapeOnly() {
        #expect(plus.contains(CGPoint(x: 354, y: 751)))  // its middle
        #expect(plus.contains(CGPoint(x: 327, y: 751)))  // its left edge
        #expect(plus.contains(CGPoint(x: 354, y: 724)))  // its top edge
        #expect(!plus.contains(CGPoint(x: 329, y: 726)))  // its square's corner, off the circle
        #expect(!plus.contains(CGPoint(x: 320, y: 751)))  // beside it
        #expect(!plus.contains(CGPoint(x: 354, y: 700)))  // above it
    }

    @Test func aRoundedPanelKeepsItsCornersOut() {
        let panel = FloatingControlArea(frame: CGRect(x: 20, y: 400, width: 362, height: 379), cornerRadius: 34)
        #expect(panel.contains(CGPoint(x: 200, y: 600)))
        #expect(panel.contains(CGPoint(x: 21, y: 600)))
        #expect(!panel.contains(CGPoint(x: 22, y: 402)))
    }

    @Test func openItTakesEveryTouch() {
        var open = plus
        open.everywhere = true
        #expect(open.contains(CGPoint(x: 10, y: 10)))
        #expect(open.contains(CGPoint(x: 354, y: 751)))
    }
}
#endif
