import CoreGraphics
import Testing
@testable import CmuxMobileSupport

/// `ChatBottomPin` (I36): what sits right above the composer stays right above it.
struct ChatBottomPinTests {
    @Test func aRisingComposerCarriesAScrolledUpReader() {
        // The keyboard rose 300 pt: the content moves up by the same amount.
        #expect(CGFloat(1_000).chatBottomPinOffset(insetDelta: 300, minOffset: -100, maxOffset: 4_000) == 1_300)
    }

    @Test func aFallingComposerBringsTheContentDown() {
        #expect(CGFloat(1_300).chatBottomPinOffset(insetDelta: -300, minOffset: -100, maxOffset: 4_000) == 1_000)
    }

    @Test func aGrowingComposerMovesTheContentWithIt() {
        // One composer line (22 pt) more and one less.
        let grown = CGFloat(500).chatBottomPinOffset(insetDelta: 22, minOffset: -100, maxOffset: 4_000)
        #expect(grown == 522)
        #expect(grown.chatBottomPinOffset(insetDelta: -22, minOffset: -100, maxOffset: 4_000) == 500)
    }

    @Test func theOffsetStaysInTheScrollRange() {
        // Near the top, a hiding keyboard cannot pull the content past the first message.
        #expect(CGFloat(50).chatBottomPinOffset(insetDelta: -300, minOffset: -100, maxOffset: 4_000) == -100)
        // Past the newest message: held at the bottom.
        #expect(CGFloat(3_900).chatBottomPinOffset(insetDelta: 300, minOffset: -100, maxOffset: 4_000) == 4_000)
        // Content shorter than the space: the lowest offset wins.
        #expect(CGFloat(0).chatBottomPinOffset(insetDelta: 40, minOffset: -100, maxOffset: -200) == -100)
    }

    @Test func theContentAtTheComposerIsInContentCoordinates() {
        #expect(CGFloat(1_000).chatBottomPinContentY(composerTop: 700, scrollTop: 0) == 1_700)
        #expect(CGFloat(1_000).chatBottomPinContentY(composerTop: 700, scrollTop: 100) == 1_600)
    }

    @Test func framesWhereTheContentRidesTheComposerAreNotBreaks() {
        var meter = ChatBottomPinMeter()
        // The composer rises 10 pt a frame and the content moves with it: the content's y at the
        // composer's edge holds.
        for frame in 0..<30 {
            meter.add(composerTop: 700 - CGFloat(frame) * 10, contentY: 1_700)
        }
        #expect(meter.frames == 29)
        #expect(meter.breaks == 0)
        #expect(meter.drift == 0)
    }

    @Test func aContentThatHoldsStillWhileTheComposerRisesBreaksEveryFrame() {
        var meter = ChatBottomPinMeter()
        // The old rule for a scrolled-up reader: the offset stays, so the edge eats into the content.
        for frame in 0..<5 {
            let top = 700 - CGFloat(frame) * 10
            meter.add(composerTop: top, contentY: CGFloat(1_000).chatBottomPinContentY(composerTop: top, scrollTop: 0))
        }
        #expect(meter.breaks == 4)
        #expect(meter.largest == 10)
        #expect(meter.drift == -40)
    }

    @Test func aJumpThatLandsBeforeTheComposerIsOneBreak() {
        var meter = ChatBottomPinMeter()
        // The content jumped to its end place in one frame, then the composer travelled to it.
        meter.add(composerTop: 700, contentY: 1_700)
        meter.add(composerTop: 690, contentY: 1_990)
        for frame in 2..<31 {
            meter.add(composerTop: 700 - CGFloat(frame) * 10, contentY: 1_990)
        }
        #expect(meter.breaks == 1)
        #expect(meter.largest == 290)
    }

    @Test func scrollingWithTheComposerStillIsNotJudged() {
        var meter = ChatBottomPinMeter()
        for frame in 0..<10 {
            meter.add(composerTop: 700, contentY: 1_700 - CGFloat(frame) * 30)
        }
        #expect(meter.frames == 0)
        #expect(meter.breaks == 0)
    }

    @Test func aFingerScrollingPastTheComposerIsTheReadersOwn() {
        var meter = ChatBottomPinMeter()
        // An interactive dismissal: the finger drags the content down 8 pt a frame; the keyboard
        // (and composer) catches up with it, rides it, then lands at rest while the finger goes on.
        meter.add(composerTop: 486, contentY: 4_140, fingerDriving: true)
        meter.add(composerTop: 490, contentY: 4_139.3, fingerDriving: true)
        meter.add(composerTop: 498, contentY: 4_139.3, fingerDriving: true)
        meter.add(composerTop: 802.7, contentY: 4_139.3, fingerDriving: true)
        meter.add(composerTop: 807.3, contentY: 4_136, fingerDriving: true)
        #expect(meter.breaks == 0)
        #expect(meter.drift == 0)
        // The content lagging behind the composer under the finger is still a break.
        meter.add(composerTop: 815.3, contentY: 4_140, fingerDriving: true)
        #expect(meter.breaks == 1)
    }

    @Test func subPointPartingIsWithinTolerance() {
        var meter = ChatBottomPinMeter()
        meter.add(composerTop: 700, contentY: 1_700)
        meter.add(composerTop: 690, contentY: 1_700.4)
        meter.add(composerTop: 680, contentY: 1_700)
        #expect(meter.breaks == 0)
        meter.reset()
        #expect(meter.frames == 0)
    }
}
