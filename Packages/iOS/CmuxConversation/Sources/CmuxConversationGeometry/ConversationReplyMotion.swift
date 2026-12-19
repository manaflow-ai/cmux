#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Messages' reply motion, read from ChatKit on iOS 26.5 and 27.0 (the two
/// agree on every value): `CKBalloonSwipeController` for swipe-to-reply,
/// `CKUIBehavior` for its thresholds, and the inline-reply layout dynamics of
/// `CKTranscriptCompositionalLayout` for the bubble's trip into the thread
/// and back.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationReplyMotion {
    // MARK: Swipe to reply

    /// `swipeToReplyConfirmThreshold`: past this the swipe commits.
    public static let confirmThreshold: CGFloat = 40
    /// `swipeToReplyShowIndicatorThreshold`: the arrow starts to appear here.
    public static let showIndicatorThreshold: CGFloat = 22
    /// A swipe only starts within 18 degrees of horizontal.
    public static let maximumSwipeAngle: CGFloat = 18
    /// `initialReplyIndicatorScale` / `finalReplyIndicatorScale` / `maxPulseReplyIndicatorScale`.
    public static let indicatorInitialScale: CGFloat = 0.4
    public static let indicatorFinalScale: CGFloat = 1
    public static let indicatorPulseScale: CGFloat = 1.15
    /// `initialReplyIndicatorBlurRadius`, faded to sharp as the arrow grows.
    public static let indicatorInitialBlurRadius: CGFloat = 4.5
    /// `replyToSelfButtonOffset`: an outgoing bubble's arrow drifts this far left.
    public static let outgoingIndicatorDrift: CGFloat = 12
    /// `replyIndicatorPulseAnimationDuration`; the haptic plays a quarter in.
    public static let pulseDuration: TimeInterval = 0.3
    /// `replyIndicatorResetAnimationDuration` (ease in-out) and
    /// `balloonResetAnimationDuration` (ease out).
    public static let indicatorResetDuration: TimeInterval = 0.4
    public static let bubbleResetDuration: TimeInterval = 0.25
    /// The touch must land on the bubble; narrow bubbles count as at least this wide.
    public static let minimumSwipeAreaWidth: CGFloat = 156
    /// An incoming bubble's swipe area starts this far in.
    public static let incomingSwipeAreaInset: CGFloat = 28

    /// How far the bubble follows a finger `translation` points to the right:
    /// 1:1 up to the threshold, then logarithmic (40 · (1 + 0.7 · log10(t / 40))).
    public static func bubbleOffset(forTranslation translation: CGFloat) -> CGFloat {
        guard translation >= confirmThreshold else { return max(0, translation) }
        return confirmThreshold * (1 + 0.7 * log10(translation / confirmThreshold))
    }

    /// How far a bubble that takes no reply moves under a reply swipe: a resistive pull that
    /// never reaches the arrow (`showIndicatorThreshold`), so it reads as "not here" and settles back.
    public static let rubberBandLimit: CGFloat = 14

    public static func rubberBandOffset(forTranslation translation: CGFloat) -> CGFloat {
        let t = max(0, translation)
        return rubberBandLimit * (1 - exp(-t / 80))
    }

    /// The arrow's growth for a bubble `offset`: 0 until 22 pt, 1 at 40 pt.
    public static func indicatorProgress(forOffset offset: CGFloat) -> CGFloat {
        min(1, max(0, (offset - showIndicatorThreshold) / (confirmThreshold - showIndicatorThreshold)))
    }

    public static func indicatorScale(forProgress progress: CGFloat) -> CGFloat {
        indicatorInitialScale + (indicatorFinalScale - indicatorInitialScale) * progress
    }

    /// Left edge of the arrow's box: the bubble's leading edge on both sides.
    /// (ChatKit's arithmetic suggests an incoming arrow sits past the 6 pt
    /// tail; Messages on a device draws it at the edge.)
    public static func indicatorMinX(balloon: CGRect, isOutgoing: Bool) -> CGFloat {
        balloon.minX
    }

    /// The arrow's 26 pt box (`CKSwipeActionIndicator`'s preferred size).
    public static let indicatorSize: CGFloat = 26

    /// The parts of a transcript row a reply swipe could carry.
    public enum SwipePart: Sendable, CaseIterable {
        /// The bubble, photo, link card or document and what is drawn in it.
        case balloon
        /// The tapback platter hanging off the bubble.
        case tapback
        /// A group sender's avatar beside the bubble.
        case avatar
        /// A group sender's name over the bubble.
        case senderName
        /// The quoted message over a reply and its thread line.
        case replyQuote
    }

    /// Whether `part` slides right with the bubble during a reply swipe.
    /// ChatKit applies `swipeToReplyLayoutOffset` only to the message
    /// display view (`CKTranscriptMessageContentCell`) and, through
    /// `transcriptBalloonCell:didTranslateBalloonByDelta:`, to the tapback
    /// cells; the avatar, sender name and quoted message stay where they
    /// are, so the arrow grows in the gap the bubble leaves, uncovered.
    public static func followsSwipe(_ part: SwipePart) -> Bool {
        switch part {
        case .balloon, .tapback: true
        case .avatar, .senderName, .replyQuote: false
        }
    }

    /// Where the arrow draws for a bubble `offset`: its box parked at
    /// `restingCenter`, scaled about its center as it grows, an outgoing
    /// arrow drifting left in the scaled space. `nil` before it shows.
    public static func indicatorFrame(restingCenter: CGPoint, isOutgoing: Bool, offset: CGFloat) -> CGRect? {
        guard offset > showIndicatorThreshold else { return nil }
        let progress = indicatorProgress(forOffset: offset)
        let scale = indicatorScale(forProgress: progress)
        let drift = isOutgoing ? -outgoingIndicatorDrift * progress : 0
        let side = indicatorSize * scale
        return CGRect(x: restingCenter.x + drift * scale - side / 2, y: restingCenter.y - side / 2, width: side, height: side)
    }

    /// Whether a pan with this velocity is horizontal enough to be a reply swipe.
    public static func isSwipeAngle(velocity: CGPoint) -> Bool {
        guard velocity.x != 0 else { return false }
        return abs(atan(velocity.y / velocity.x)) * 180 / .pi <= maximumSwipeAngle
    }

    /// The part of a bubble where a reply swipe may start (ChatKit's
    /// `_swipeToReplySafeSwipeRect`, left-to-right layout).
    public static func swipeArea(bubble: CGRect, isOutgoing: Bool) -> CGRect {
        var area = bubble
        if !isOutgoing { area.origin.x += incomingSwipeAreaInset }
        if area.width < minimumSwipeAreaWidth {
            let grow = minimumSwipeAreaWidth - area.width
            if isOutgoing { area.origin.x -= grow }
            area.size.width += grow
        }
        return area
    }

    // MARK: The trip into the thread and back

    /// `replyTranscriptBackgroundBlurAnimationTime`: the blur and the thread's
    /// fade, in and out, on UIKit's default ease in-out curve.
    public static let backgroundDuration: TimeInterval = 0.3

    /// The swiped bubble's horizontal offset as a share of the release offset,
    /// for `progress` (0...1) of its vertical trip: ChatKit's
    /// `curveValueForSwipeWithVelocity:t:`, the y of a cubic Bézier through
    /// (0,1), (0,1.5), (0.8,1), (1,0) evaluated at t. It swings about 20 %
    /// further out early on and is home when the bubble lands.
    public static func offsetCurve(progress t: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        let u = 1 - t
        return u * u * u + 4.5 * t * u * u + 3 * t * t * u
    }

    /// Per-frame easing of one bubble in the thread's layout dynamics: items
    /// farther from the vertical middle get a lower value and move faster.
    /// `centerY` and `referenceY` (half the transcript height) are in the
    /// same space; `animatingOut` uses the quicker return values.
    public static func easing(centerY: CGFloat, itemHeight: CGFloat, referenceY: CGFloat, viewHeight: CGFloat, animatingOut: Bool) -> CGFloat {
        let near: CGFloat = animatingOut ? 0.84 : 0.89
        let far: CGFloat = animatingOut ? 0.775 : 0.825
        guard viewHeight > 0 else { return near }
        var total: CGFloat = 0
        for k in [-1, 0, 1] as [CGFloat] {
            let p = min(1, max(0, (abs(centerY - referenceY) + k * 0.5 * itemHeight) / viewHeight))
            let eased = 1 - (1 - p) * (1 - p) * (1 - p)
            total += near + (far - near) * eased
        }
        return total / 3
    }

    /// A thread row's easing for the whole trip, in or out. Messages fixes it
    /// once, from where the row is when the trip starts (window space), and
    /// paces it from the middle of the whole view, so a row covers the same
    /// share of what's left every frame. On an iPhone 17 Pro Max a 62 pt
    /// bubble starting centred at y 401 covers 12.5 % per frame at every
    /// point of its 129 pt trip into the thread, and 16.9 % per frame on
    /// the way back from y 527.
    public static func threadEasing(startCenterY: CGFloat, itemHeight: CGFloat, viewHeight: CGFloat, animatingOut: Bool) -> CGFloat {
        easing(centerY: startCenterY, itemHeight: itemHeight, referenceY: viewHeight / 2, viewHeight: viewHeight, animatingOut: animatingOut)
    }

    /// The share of the remaining distance a bubble covers in a frame of
    /// `frameDuration` seconds: `1 - easing` per 60th of a second,
    /// compounded, so the trip reads the same at any frame rate. (ChatKit's
    /// arithmetic, `r (1 - r^n) / (1 - r)`, agrees at 60 Hz; a ProMotion
    /// recording of Messages, and its 1.15-frame first step, only fit the
    /// compounded form.)
    public static func step(easing: CGFloat, frameDuration: TimeInterval) -> CGFloat {
        let n = CGFloat(max(frameDuration, 0) * 60)
        guard easing > 0 else { return 1 }
        return min(1, 1 - pow(min(easing, 1), n))
    }

    /// When a bubble is this close to its slot it snaps there: 0.25 px going
    /// in, 2 px coming back (Messages lands a returning row from 0.68 pt).
    public static func snapDistance(scale: CGFloat, animatingOut: Bool) -> CGFloat {
        (animatingOut ? 2 : 0.25) / max(scale, 1)
    }

    /// Backing-transcript opacity while the thread is up: outgoing text
    /// bubbles 0.7, photos and attachments 0.4, everything else 1.
    public static let backingOutgoingTextAlpha: CGFloat = 0.7
    public static let backingAttachmentAlpha: CGFloat = 0.4
}

extension ConversationReplyMotion {
    /// Core Animation's ease in-out (cubic Bézier 0.42, 0, 0.58, 1) at `x`.
    public static func easeInOut(_ x: CGFloat) -> CGFloat {
        cubicBezierY(x: x, c1: CGPoint(x: 0.42, y: 0), c2: CGPoint(x: 0.58, y: 1))
    }

    /// y of the unit cubic Bézier through (0,0), `c1`, `c2`, (1,1) where its x is `x`.
    public static func cubicBezierY(x: CGFloat, c1: CGPoint, c2: CGPoint) -> CGFloat {
        let x = min(1, max(0, x))
        func coordinate(_ t: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        var low: CGFloat = 0
        var high: CGFloat = 1
        var t = x
        for _ in 0..<40 {
            let value = coordinate(t, c1.x, c2.x)
            if abs(value - x) < 1e-6 { break }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return coordinate(t, c1.y, c2.y)
    }
}
