@testable import CmuxTabsKit
import CoreGraphics
import Foundation
import Testing

/// The dock's landing (I22, Aziz 2026-12-03: "the tab rect ends up in the wrong place and wrong
/// scale"): the card's rect at the lift grows straight into the screen, and the trace that the UI
/// tests read says when it did not.
struct QuickSlideLandingTests {
    private let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    private let card = CGRect(x: 30, y: 218, width: 185, height: 402)

    /// A spring with no bounce (critically damped), as `QuickSlideLayer.landingSpring` is.
    private func spring(_ t: Double, response: Double = 0.38) -> CGFloat {
        let w = 2 * Double.pi / response
        return CGFloat(1 - (1 + w * t) * exp(-w * t))
    }

    private func trace(_ progress: (Double) -> CGFloat, frames: Int = 40, hz: Double = 60) -> QuickSlideLandTrace {
        var trace = QuickSlideLandTrace(variant: "test", from: card, to: screen)
        for k in 0..<frames {
            let t = Double(k) / hz
            let p = progress(t)
            trace.frames.append(.init(t: t, progress: p, rect: QuickSlideLanding.rect(from: card, to: screen, progress: p),
                                      radius: QuickSlideLanding.radius(from: 18, to: 55, progress: p), opacity: 1))
        }
        return trace
    }

    @Test func theLandingStartsOnTheCardAndEndsOnThePage() {
        #expect(QuickSlideLanding.rect(from: card, to: screen, progress: 0) == card)
        #expect(QuickSlideLanding.rect(from: card, to: screen, progress: 1) == screen)
        // Every edge moves one way, straight.
        var last = card
        for k in 1...20 {
            let r = QuickSlideLanding.rect(from: card, to: screen, progress: CGFloat(k) / 20)
            #expect(r.minX <= last.minX && r.minY <= last.minY && r.maxX >= last.maxX && r.maxY >= last.maxY)
            last = r
        }
    }

    @Test func theCardKeepsThePagesProportions() {
        let size = QuickSlideGeometry.dockCardSize(screen: screen.size)
        #expect(abs(size.height / size.width - screen.height / screen.width) < 0.01)
        // The page in it is scaled by the card's width only.
        #expect(abs(QuickSlideLanding.contentScale(width: size.width, page: screen.size) - size.width / 402) < 0.0001)
    }

    @Test func theDockedCardFollowsTheFocusInsideTheScreen() {
        let size = CGSize(width: 185, height: 402)
        let mid = QuickSlideLanding.dockedCard(focus: 201, top: 218, card: size, screenWidth: 402, bottom: 858, open: 1)
        #expect(abs(mid.midX - 201) < 0.001 && mid.minY == 218 && mid.size == size)
        // Moved a point, moved a point: no hop from tile to tile.
        let next = QuickSlideLanding.dockedCard(focus: 202, top: 218, card: size, screenWidth: 402, bottom: 858, open: 1)
        #expect(abs(next.midX - mid.midX - 1) < 0.001)
        // At the screen's edges it stops 12 points in.
        let left = QuickSlideLanding.dockedCard(focus: 0, top: 218, card: size, screenWidth: 402, bottom: 858, open: 1)
        let right = QuickSlideLanding.dockedCard(focus: 402, top: 218, card: size, screenWidth: 402, bottom: 858, open: 1)
        #expect(abs(left.minX - 12) < 0.001 && abs(right.maxX - 390) < 0.001)
        // Opening, it grows from 86% about its top edge's middle.
        let closed = QuickSlideLanding.dockedCard(focus: 201, top: 218, card: size, screenWidth: 402, bottom: 858, open: 0)
        #expect(abs(closed.width - 185 * 0.86) < 0.001 && abs(closed.midX - 201) < 0.001 && closed.minY == 218)
        // Not past the bottom it is given.
        let short = QuickSlideLanding.dockedCard(focus: 201, top: 600, card: size, screenWidth: 402, bottom: 858, open: 1)
        #expect(short.maxY <= 858)
    }

    @Test func aSpringLandingTracesClean() {
        let t = trace { spring($0) }
        #expect(t.startError < 0.001)
        #expect(t.endError < 1)
        #expect(t.overshoot < 0.001)
        #expect(t.monotonic)
        #expect(t.jumpRatio < 2.2, "\(t.jumpRatio)")
        #expect(t.summary.hasPrefix("land test frames 40 start 0.0"))
        #expect(t.encoded.split(separator: ";").count == 40)
        #expect(t.encoded.hasPrefix("0:30.0,218.0,185.0,402.0,18.0,1.00"))
    }

    @Test func aJumpAnOvershootAndAWrongStartShow() {
        // The card leaps 15% in one frame partway.
        let jumped = trace { t in let p = spring(t); return t > 0.2 ? min(1, p + 0.15) : p }
        #expect(jumped.jumpRatio > 3, "\(jumped.jumpRatio)")
        // A bouncy spring passes the page's frame.
        let bouncy = trace { t in
            let w = 2 * Double.pi / 0.38, z = 0.6, wd = w * (1 - z * z).squareRoot()
            return CGFloat(1 - exp(-z * w * t) * (cos(wd * t) + z / (1 - z * z).squareRoot() * sin(wd * t)))
        }
        #expect(bouncy.overshoot > 5)
        #expect(!bouncy.monotonic)
        // Started from somewhere other than the card (the focus still moving, a stale rect).
        var moved = trace { spring($0) }
        moved.from = card.offsetBy(dx: 40, dy: 0)
        #expect(moved.startError >= 40)
    }

    @Test func aDroppedFrameIsNotAJump() {
        // One frame the display missed: the step doubles once.
        var t = trace { spring($0) }
        t.frames.remove(at: 5)
        #expect(t.jumpRatio < 2.6, "\(t.jumpRatio)")
    }
}
