#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

/// Values from ChatKit on iOS 26.5 and 27.0 (`CKBalloonSwipeController`,
/// `CKUIBehavior`, the inline-reply layout dynamics) and from frames of
/// Messages recorded on both simulators.
@Suite struct ConversationReplyMotionTests {
    @Test func bubbleFollowsTheFingerThenLogarithmically() {
        #expect(ConversationReplyMotion.bubbleOffset(forTranslation: -5) == 0)
        #expect(ConversationReplyMotion.bubbleOffset(forTranslation: 30) == 30)
        #expect(ConversationReplyMotion.bubbleOffset(forTranslation: 40) == 40)
        // 40 · (1 + 0.7 · log10(2)) = 48.43
        #expect(abs(ConversationReplyMotion.bubbleOffset(forTranslation: 80) - 48.4288) < 0.001)
    }

    @Test func arrowGrowsBetween22And40Points() {
        #expect(ConversationReplyMotion.indicatorProgress(forOffset: 22) == 0)
        #expect(ConversationReplyMotion.indicatorProgress(forOffset: 31) == 0.5)
        #expect(ConversationReplyMotion.indicatorProgress(forOffset: 60) == 1)
        #expect(ConversationReplyMotion.indicatorScale(forProgress: 0) == 0.4)
        #expect(ConversationReplyMotion.indicatorScale(forProgress: 1) == 1)
    }

    @Test func onlyNearlyHorizontalSwipesStart() {
        #expect(ConversationReplyMotion.isSwipeAngle(velocity: CGPoint(x: 100, y: 30)))
        #expect(!ConversationReplyMotion.isSwipeAngle(velocity: CGPoint(x: 100, y: 35)))
        #expect(!ConversationReplyMotion.isSwipeAngle(velocity: .zero))
    }

    @Test func swipeAreaIsTheBubbleAtLeast156Wide() {
        let narrow = CGRect(x: 300, y: 0, width: 60, height: 40)
        #expect(ConversationReplyMotion.swipeArea(bubble: narrow, isOutgoing: true) == CGRect(x: 204, y: 0, width: 156, height: 40))
        #expect(ConversationReplyMotion.swipeArea(bubble: narrow, isOutgoing: false) == CGRect(x: 328, y: 0, width: 156, height: 40))
        let wide = CGRect(x: 16, y: 0, width: 200, height: 40)
        #expect(ConversationReplyMotion.swipeArea(bubble: wide, isOutgoing: false) == CGRect(x: 44, y: 0, width: 200, height: 40))
    }

    @Test func offsetCurveOvershootsThenLandsHome() {
        #expect(ConversationReplyMotion.offsetCurve(progress: 0) == 1)
        #expect(abs(ConversationReplyMotion.offsetCurve(progress: 0.3) - 1.1935) < 0.0001)
        #expect(abs(ConversationReplyMotion.offsetCurve(progress: 0.5) - 1.0625) < 0.0001)
        #expect(ConversationReplyMotion.offsetCurve(progress: 1) == 0)
    }

    @Test func easingRunsFasterAwayFromTheMiddleAndOnTheWayOut() {
        let mid = ConversationReplyMotion.easing(centerY: 437, itemHeight: 0, referenceY: 437, viewHeight: 874, animatingOut: false)
        let far = ConversationReplyMotion.easing(centerY: 874, itemHeight: 0, referenceY: 437, viewHeight: 874, animatingOut: false)
        let out = ConversationReplyMotion.easing(centerY: 437, itemHeight: 0, referenceY: 437, viewHeight: 874, animatingOut: true)
        #expect(abs(mid - 0.89) < 0.0001)
        #expect(far < mid && far > 0.825)
        #expect(abs(out - 0.84) < 0.0001)
        // One 60 Hz frame covers 1 - easing of the remaining distance.
        #expect(abs(ConversationReplyMotion.step(easing: 0.89, frameDuration: 1.0 / 60) - 0.11) < 0.0001)
    }

    /// Messages on an iPhone 17 Pro Max (956 pt tall, 60 fps recording):
    /// every row covers a constant share of its remaining trip per frame,
    /// set by where it starts. A 62 pt bubble leaving the transcript at
    /// y 401 covered 12.5 % per frame and 16.9 % coming back from its thread
    /// slot at y 527; the 44 pt bottom bubble (y 543 -> 539) 12.3 % in and
    /// 17 % back.
    @Test func threadEasingIsFixedWhereTheTripStartsAndPacedFromTheViewMiddle() {
        func perFrame(_ center: CGFloat, _ height: CGFloat, out: Bool) -> CGFloat {
            let easing = ConversationReplyMotion.threadEasing(startCenterY: center, itemHeight: height, viewHeight: 956, animatingOut: out)
            return ConversationReplyMotion.step(easing: easing, frameDuration: 1.0 / 60)
        }
        #expect(abs(perFrame(401, 62, out: false) - 0.125) < 0.002)
        #expect(abs(perFrame(527, 62, out: true) - 0.169) < 0.002)
        #expect(abs(perFrame(543, 44, out: false) - 0.123) < 0.002)
        #expect(abs(perFrame(539, 44, out: true) - 0.170) < 0.003)
    }

    /// Going in a row lands within 0.25 px of its slot; coming back Messages
    /// snaps it home from 2 px out (0.68 pt left -> home in one frame).
    @Test func snapDistanceIsWiderOnTheWayBack() {
        #expect(ConversationReplyMotion.snapDistance(scale: 3, animatingOut: false) == 0.25 / 3)
        #expect(ConversationReplyMotion.snapDistance(scale: 3, animatingOut: true) == 2.0 / 3)
    }

    /// The arrow's 26 pt box starts at the bubble's leading edge on both
    /// sides: Messages draws an incoming arrow's centre 12.1 pt right of the
    /// bubble body (20.4 -> 32.5 pt), not past the 6 pt tail.
    @Test func arrowBoxStartsAtTheBubbleEdge() {
        let incoming = CGRect(x: 16, y: 0, width: 200, height: 40)
        #expect(ConversationReplyMotion.indicatorMinX(balloon: incoming, isOutgoing: false) == 16)
        let outgoing = CGRect(x: 200, y: 0, width: 200, height: 40)
        #expect(ConversationReplyMotion.indicatorMinX(balloon: outgoing, isOutgoing: true) == 200)
    }

    @Test func easeInOutMatchesCoreAnimation() {
        #expect(ConversationReplyMotion.easeInOut(0) == 0)
        #expect(abs(ConversationReplyMotion.easeInOut(0.5) - 0.5) < 0.0001)
        #expect(abs(ConversationReplyMotion.easeInOut(1) - 1) < 0.0001)
        #expect(ConversationReplyMotion.easeInOut(0.25) < 0.25)
    }

    /// A slow swipe on a group row, laid out as on a 402 pt phone: avatar
    /// 32 pt at the 16 pt margin, bubble 7 pt past it, arrow parked at the
    /// bubble's resting leading edge. Messages moves only the balloon and
    /// its tapbacks (`swipeToReplyLayoutOffset` reaches the message display
    /// view and the associated tapback cells); the avatar, sender name and
    /// quoted message are separate transcript items that stay put, so the
    /// arrow grows in the gap the bubble leaves and nothing covers it.
    @Test func slowSwipeArrowIsNeverCoveredByTheRow() {
        let balloon = CGRect(x: 55, y: 20, width: 140, height: 36)
        let avatar = CGRect(x: 16, y: balloon.maxY - 32, width: 32, height: 32)
        let center = CGPoint(x: balloon.minX + ConversationReplyMotion.indicatorSize / 2, y: balloon.midY)
        for step in 0...160 {
            let translation = CGFloat(step) / 2
            let offset = ConversationReplyMotion.bubbleOffset(forTranslation: translation)
            guard let arrow = ConversationReplyMotion.indicatorFrame(restingCenter: center, isOutgoing: false, offset: offset) else { continue }
            let movedAvatar = avatar.offsetBy(dx: ConversationReplyMotion.followsSwipe(.avatar) ? offset : 0, dy: 0)
            #expect(!movedAvatar.intersects(arrow), "avatar covers the arrow at \(offset) pt")
            #expect(!balloon.offsetBy(dx: offset, dy: 0).intersects(arrow), "bubble covers the arrow at \(offset) pt")
        }
        #expect(ConversationReplyMotion.followsSwipe(.balloon))
        #expect(ConversationReplyMotion.followsSwipe(.tapback))
        #expect(!ConversationReplyMotion.followsSwipe(.avatar))
        #expect(!ConversationReplyMotion.followsSwipe(.senderName))
        #expect(!ConversationReplyMotion.followsSwipe(.replyQuote))
    }

    @Test func outgoingArrowStaysInTheGapItsBubbleLeaves() {
        let balloon = CGRect(x: 200, y: 0, width: 186, height: 36)
        let center = CGPoint(x: balloon.minX + ConversationReplyMotion.indicatorSize / 2, y: balloon.midY)
        for step in 0...160 {
            let offset = ConversationReplyMotion.bubbleOffset(forTranslation: CGFloat(step) / 2)
            guard let arrow = ConversationReplyMotion.indicatorFrame(restingCenter: center, isOutgoing: true, offset: offset) else { continue }
            #expect(!balloon.offsetBy(dx: offset, dy: 0).intersects(arrow), "bubble covers the arrow at \(offset) pt")
        }
        // Full size and drifted 12 pt left at the threshold.
        #expect(ConversationReplyMotion.indicatorFrame(restingCenter: center, isOutgoing: true, offset: 40) == CGRect(x: 188, y: 5, width: 26, height: 26))
    }

    /// A bubble that takes no reply (not sent yet) still answers a reply swipe (I27: "it refuses to
    /// swipe right"): a resistive pull that never uncovers the arrow, so it never reads as a reply.
    @Test func aRowThatTakesNoReplyRubberBandsShortOfTheArrow() {
        #expect(ConversationReplyMotion.rubberBandOffset(forTranslation: -10) == 0)
        var previous: CGFloat = 0
        for step in 1...400 {
            let offset = ConversationReplyMotion.rubberBandOffset(forTranslation: CGFloat(step))
            #expect(offset > previous, "the pull keeps answering the finger at \(step) pt")
            #expect(offset < ConversationReplyMotion.showIndicatorThreshold, "no arrow at \(step) pt")
            previous = offset
        }
        #expect(ConversationReplyMotion.rubberBandOffset(forTranslation: 40) > 5, "visible within a short swipe")
    }
}
