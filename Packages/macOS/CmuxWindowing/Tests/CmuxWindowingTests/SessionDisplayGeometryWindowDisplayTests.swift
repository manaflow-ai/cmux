import CoreGraphics
import Testing

@testable import CmuxWindowing

/// Telling a window macOS moved to another display apart from one that only
/// moved on its own display (issue #1620).
@Suite
struct SessionDisplayGeometryWindowDisplayTests {
    private let builtIn = SessionDisplayGeometry(
        displayID: 1,
        stableID: "uuid:BUILTIN",
        frame: CGRect(x: 0, y: 0, width: 1_512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1_512, height: 944)
    )
    // External monitor placed to the left of the built-in.
    private let external = SessionDisplayGeometry(
        displayID: 2,
        stableID: "uuid:EXTERNAL",
        frame: CGRect(x: -1_920, y: 0, width: 1_920, height: 1_080),
        visibleFrame: CGRect(x: -1_920, y: 0, width: 1_920, height: 1_055)
    )

    @Test
    func windowMovedToTheBuiltInDisplayHasLeftTheExternal() {
        let movedToBuiltIn = CGRect(x: 220, y: 160, width: 1_000, height: 700)
        #expect([builtIn, external].window(at: movedToBuiltIn, hasLeft: external))
        #expect(![builtIn, external].window(at: movedToBuiltIn, hasLeft: builtIn))
    }

    @Test
    func windowMovedOrResizedOnItsOwnDisplayHasNotLeft() {
        let shifted = CGRect(x: -1_300, y: 120, width: 900, height: 650)
        #expect(![builtIn, external].window(at: shifted, hasLeft: external))
    }

    @Test
    func windowMostlyOnItsOwnDisplayHasNotLeft() {
        // 900 of 1,000 points wide on the external, 100 on the built-in.
        let straddling = CGRect(x: -900, y: 200, width: 1_000, height: 600)
        #expect(![builtIn, external].window(at: straddling, hasLeft: external))
    }

    @Test
    func windowMostlyOnAnotherDisplayHasLeft() {
        // 100 of 1,000 points wide on the external, 900 on the built-in.
        let straddling = CGRect(x: -100, y: 200, width: 1_000, height: 600)
        #expect([builtIn, external].window(at: straddling, hasLeft: external))
    }

    @Test
    func windowSplitEvenlyStaysWithItsDisplay() {
        let even = CGRect(x: -500, y: 200, width: 1_000, height: 600)
        #expect(![builtIn, external].window(at: even, hasLeft: external))
        #expect(![builtIn, external].window(at: even, hasLeft: builtIn))
    }

    @Test
    func windowOnNoDisplayHasNotLeft() {
        // Stranded windows belong to the reachability clamp, not to recovery.
        let offEveryDisplay = CGRect(x: 5_000, y: 5_000, width: 800, height: 600)
        #expect(![builtIn, external].window(at: offEveryDisplay, hasLeft: external))
    }

    @Test
    func singleDisplayHasNowhereToLeaveTo() {
        let anywhere = CGRect(x: 220, y: 160, width: 1_000, height: 700)
        #expect(![builtIn].window(at: anywhere, hasLeft: builtIn))
        #expect(![SessionDisplayGeometry]().window(at: anywhere, hasLeft: builtIn))
    }

    @Test
    func mirroredDisplaysAreNotALeave() {
        // Mirrored displays share a frame; neither shows more of the window.
        let mirror = SessionDisplayGeometry(
            displayID: 3,
            stableID: "uuid:MIRROR",
            frame: builtIn.frame,
            visibleFrame: builtIn.visibleFrame
        )
        let window = CGRect(x: 220, y: 160, width: 1_000, height: 700)
        #expect(![builtIn, mirror].window(at: window, hasLeft: builtIn))
    }

    @Test
    func displaysWithoutIDsAreToldApartByFrame() {
        let builtInNoID = SessionDisplayGeometry(
            displayID: nil,
            stableID: "uuid:SAME-PANEL",
            frame: builtIn.frame,
            visibleFrame: builtIn.visibleFrame
        )
        let externalNoID = SessionDisplayGeometry(
            displayID: nil,
            stableID: "uuid:SAME-PANEL",
            frame: external.frame,
            visibleFrame: external.visibleFrame
        )
        let movedToBuiltIn = CGRect(x: 220, y: 160, width: 1_000, height: 700)
        #expect([builtInNoID, externalNoID].window(at: movedToBuiltIn, hasLeft: externalNoID))
        #expect(![builtInNoID, externalNoID].window(at: movedToBuiltIn, hasLeft: builtInNoID))
    }

    @Test
    func degenerateWindowFrameHasNotLeft() {
        let infinite = CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 600)
        #expect(![builtIn, external].window(at: infinite, hasLeft: external))
        #expect(![builtIn, external].window(at: .null, hasLeft: external))
    }
}
