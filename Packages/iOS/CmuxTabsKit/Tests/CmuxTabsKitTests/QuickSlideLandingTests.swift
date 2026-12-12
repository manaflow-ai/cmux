@testable import CmuxTabsKit
import CoreGraphics
import Foundation
#if os(iOS)
import SwiftUI
#endif
import Testing

/// The dock's landing (I22, Aziz 2026-12-03: "the tab rect ends up in the wrong place and wrong
/// scale"): the card's rect at the lift grows straight into the screen, and the trace that the UI
/// tests read says when it did not.
struct QuickSlideLandingTests {
    private let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    private let card = CGRect(x: 30, y: 218, width: 185, height: 402)

    /// A spring with no bounce (critically damped): what `QuickSlideLanding.curve` is fitted to.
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
        let size = QuickSlideLanding.cardSize(screen: screen.size)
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

    @Test func theLandingCurveIsTheSpringEndingOnThePage() {
        let d = QuickSlideLanding.duration
        // Within 1.5% of the way of the spring it replaces, at every point of its 400 ms.
        for k in 0...40 {
            let t = d * Double(k) / 40
            #expect(abs(QuickSlideLanding.timing(CGFloat(t / d)) - spring(t)) < 0.015, "t \(t)")
        }
        #expect(QuickSlideLanding.timing(0) == 0)
        #expect(abs(QuickSlideLanding.timing(1) - 1) < 0.0001)
        // Drawn at 60 Hz and at 120 Hz, its last frame is the page and no step stands out.
        for hz in [60.0, 120.0] {
            let frames = Int((d * hz).rounded())
            let t = trace({ QuickSlideLanding.timing(CGFloat($0 / d)) }, frames: frames + 1, hz: hz)
            #expect(t.endError < 0.01)
            #expect(t.jumpRatio < 1.3, "\(hz) Hz: \(t.jumpRatio)")
            #expect(t.overshoot < 0.001 && t.monotonic)
        }
    }

    @Test func aSpringsUndrawnTailReadsAsAJump() {
        // What the 16e run (0f4413f3) traced: the spring drawn until SwiftUI stopped at about 98.4%
        // of the way (396 ms in), then, 370 ms later, one frame on the page. That run read 4.03.
        var t = trace { spring($0) }
        t.frames = t.frames.filter { $0.progress < 0.985 }
        let last = t.frames.last!
        t.frames.append(.init(t: last.t + 0.4, progress: 1, rect: screen, radius: 55, opacity: 0))
        #expect(t.jumpRatio > 3, "\(t.jumpRatio)")
    }

    @Test func aDroppedFrameIsNotAJump() {
        // One frame the display missed: the step doubles once.
        var t = trace { spring($0) }
        t.frames.remove(at: 5)
        #expect(t.jumpRatio < 2.6, "\(t.jumpRatio)")
    }

    #if os(iOS)
    /// iPhone Duo's inner display, landscape, the Workspaces list shown: the page runs under the list
    /// (320 points) and the side strip (84), its terminal in the 547-point band between. The dock's
    /// card is that band's shape, as the grid's cards are; its stills are the whole page at the card's
    /// scale, and the landing widens what the card shows from the band to the whole page.
    @Test func onTheInnerDisplayTheDocksCardIsTheBand() {
        let size = CGSize(width: 951, height: 669)
        var g = QuickSlideGeometry(size: size, strip: .zero, count: 3, railBottom: 0, dropBottom: 0,
                                   safeLeading: 320, safeTrailing: 84, bandCards: true)
        #expect(g.shownMinX == 320 && g.shownWidth == 547)
        let card = g.dockCardSize
        #expect(card.width == 190)
        #expect(abs(card.height / card.width - 669.0 / 547) < 0.01, "\(card)")
        let still = g.dockStillSize
        #expect(abs(still.width - 190 * 951.0 / 547) < 0.001 && still.height == card.height, "\(still)")
        // The span: the band docked, the whole page landed, every edge straight between.
        let docked = OverviewLayout.pageSpan(shownMinX: 320, shownWidth: 547, pageWidth: 951, cardward: 1)
        let landed = OverviewLayout.pageSpan(shownMinX: 320, shownWidth: 547, pageWidth: 951, cardward: 0)
        #expect(docked.minX == 320 && docked.width == 547 && landed.minX == 0 && landed.width == 951)
        let half = OverviewLayout.pageSpan(shownMinX: 320, shownWidth: 547, pageWidth: 951, cardward: 0.5)
        #expect(half.minX == 160 && half.width == 749)
        // The list's opaque ground over the leading inset: the landing grows the card into what is
        // seen of the page, past the list, the band's leading edge staying on the card's.
        g.coveredLeading = 320
        #expect(g.seenRect == CGRect(x: 320, y: 0, width: 631, height: 669))
        let seen = OverviewLayout.pageSpan(seenMinX: 320, shownMinX: 320, shownWidth: 547, pageWidth: 951, cardward: 0)
        #expect(seen.minX == 320 && seen.width == 631)
        let seenHalf = OverviewLayout.pageSpan(seenMinX: 320, shownMinX: 320, shownWidth: 547, pageWidth: 951, cardward: 0.5)
        #expect(seenHalf.minX == 320 && seenHalf.width == 589)
        g.coveredLeading = 0

        // iPhone (no band cards), even with side insets in landscape: the screen's card, the still
        // the card's own size, as before.
        g.bandCards = false
        g.size = CGSize(width: 874, height: 402)
        g.safeLeading = 62
        g.safeTrailing = 62
        #expect(g.shownMinX == 0 && g.shownWidth == 874)
        #expect(g.dockCardSize == QuickSlideLanding.cardSize(screen: g.size))
        #expect(g.dockStillSize == g.dockCardSize)
        let portrait = QuickSlideGeometry(size: screen.size, strip: .zero, count: 3, railBottom: 0, dropBottom: 0)
        #expect(portrait.dockCardSize == QuickSlideLanding.cardSize(screen: screen.size))
        #expect(portrait.dockStillSize == portrait.dockCardSize)
    }

    /// The card's page pops as the phase animator it replaced did (a probe app on the iPhone Duo
    /// simulator; iPhone, base 1a74b198): at a swap up to 1 on its spring, held for at least the
    /// spring's duration and until the card stops moving, then back to 0.95 on the same spring.
    @Test func theDocksPagePopsToWholeAndBackToNinetyFivePercent() {
        let spring = DockPagePopCurve.spring
        #expect(DockPagePopCurve.rest == 0.95)
        #expect(spring.duration == 0.22)
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        let at = { (s: Double) in t0.addingTimeInterval(s) }
        let rest = DockPagePopCurve.Leg.resting
        #expect(rest.value(at: t0) == 0.95)
        // Up: from rest to 1 by 0.15 s, and 1 once settled.
        let up = rest.next(to: 1, at: t0)
        #expect(up.from == 0.95 && up.velocity == 0)
        #expect(abs(up.value(at: t0) - 0.95) < 1e-9)
        #expect(abs(up.value(at: at(0.15)) - 1) < 0.002)
        #expect(up.value(at: at(spring.settlingDuration + 0.001)) == 1)
        // Never past 1 by more than a hair (damping 0.8).
        for k in 0...40 { #expect(up.value(at: at(Double(k) * 0.01)) < 1.002) }
        // Back: from 1 to rest by 0.15 s after it starts.
        let back = up.next(to: 0.95, at: at(0.6))
        #expect(abs(back.from - 1) < 1e-9 && back.velocity == 0)
        #expect(abs(back.value(at: at(0.75)) - 0.95) < 0.003)
        #expect(back.value(at: at(0.6 + spring.settlingDuration + 0.001)) == 0.95)
        // A swap partway up turns back from where the page is, at the speed it had: no jump.
        let turned = up.next(to: 0.95, at: at(0.05))
        #expect(abs(turned.from - up.value(at: at(0.05))) < 1e-9 && turned.velocity > 0)
        #expect(abs(turned.value(at: at(0.05)) - up.value(at: at(0.05))) < 1e-9)
        #expect(abs(turned.value(at: at(0.055)) - up.value(at: at(0.055))) < 0.001)

        func seconds(_ d: Duration?) -> Double? {
            d.map { Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18 }
        }
        // The spring's duration from the swap, and never while the card moves.
        #expect(abs((seconds(DockPagePopCurve.hold(after: .zero, cardMoves: false)) ?? -1) - 0.22) < 1e-9)
        #expect(abs((seconds(DockPagePopCurve.hold(after: .milliseconds(100), cardMoves: false)) ?? -1) - 0.12) < 1e-9)
        #expect(DockPagePopCurve.hold(after: .milliseconds(100), cardMoves: true) == nil)
        #expect(DockPagePopCurve.hold(after: .milliseconds(700), cardMoves: false) == .zero)
    }
    #endif
}
