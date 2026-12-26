#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Geometry of the photo and video zoom between a bubble and the full-screen
/// viewer on iOS 26, where Messages hands media to Quick Look. The viewer
/// flies media on these springs on every iOS: only the media moves, never
/// the viewer's page. iOS 26 fades the media as below; on iOS 27 it stays
/// opaque the whole way (`openOpacity(progress:style:)`).
///
/// Measured at 60 fps, first in the iOS 26.5 simulator's Messages and again
/// from a recording of Messages on an iPhone (iOS 26, 440 pt wide):
/// - Opening, the media flies on a critically damped spring (omega 26.5 /s).
///   The bubble's own picture and play button leave on the first frame; the
///   full-screen picture fades in as it grows, its opacity the spring's
///   progress, over a black veil with that same opacity.
/// - Closing (the button, a flick or a released drag), the bubble's own
///   content flies back: its center on a critically damped spring (omega
///   19.4 /s) that keeps the finger's velocity, its size on a spring with a
///   little bounce that starts already moving (omega 13.5 /s, damping 0.65,
///   starting at 7.5 changes per second: it lands 9% of the change too
///   small, 0.25 s after the lift, and is at rest by 0.53 s). It is as
///   opaque as the transcript is visible through the veil.
/// - Dragging down shrinks the media by 1 pt per 1320 pt of travel while the
///   veil fades out over 500 pt (480 and 520 pt on the recording's two
///   drags; the 402 pt wide simulator read 400 pt).
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationPhotoFlight {
    public static let openOmega: Double = 26.5
    public static let closeOmega: Double = 19.4
    /// Within half a point per 400 pt of travel.
    static let settleTolerance: Double = 0.00125

    /// A critically damped spring from 0 to 1.
    public static func progress(at t: Double, omega: Double) -> CGFloat {
        guard t > 0 else { return 0 }
        guard t < settleTime(omega: omega) else { return 1 }
        return CGFloat(1 - (1 + omega * t) * exp(-omega * t))
    }

    /// When the close spring starts. Letting go of a dragged photo, Quick
    /// Look flies it back from the lift itself (one frame later it is 17%
    /// of the way to its bubble), so a recent `lift` is the start; the close
    /// button, or a lift long gone, starts it at the transition's first frame.
    public static func closeStart(lift: Double?, firstFrame: Double) -> Double {
        guard let lift, lift <= firstFrame, firstFrame - lift < 0.25 else { return firstFrame }
        return lift
    }

    /// When the spring is within `settleTolerance` of its end.
    public static func settleTime(omega: Double) -> Double {
        // Solve (1 + x) e^-x = tolerance by Newton's method on x = omega t.
        var x = 8.0
        for _ in 0..<8 {
            let f = (1 + x) * exp(-x) - settleTolerance
            let df = -x * exp(-x)
            x -= f / df
        }
        return x / omega
    }

    /// The photo's scale while dragged `translation` points down.
    public static func dragScale(translation: CGFloat) -> CGFloat {
        max(0.5, 1 - max(0, translation) / 1320)
    }

    /// How much of the viewer (its veil and chrome) shows while dragged.
    /// On the iPhone recording the transcript's white text reads 18% of its
    /// brightness at 88 to 93 pt of travel, 36% at 174 to 189 pt and 52% at
    /// 248 pt.
    public static func dragPresentation(translation: CGFloat) -> CGFloat {
        min(1, max(0, 1 - translation / 500))
    }

    // MARK: Close

    public static let closeSizeOmega: Double = 13.5
    public static let closeSizeDamping: Double = 0.65
    /// The size spring's starting speed, in whole changes per second: the
    /// same for a slow drag and a flick on the recording.
    public static let closeSizeKick: Double = 7.5
    /// The finger's speed a close keeps, in points per second per axis.
    public static let maxReleaseSpeed: CGFloat = 3000

    /// The bouncy spring of the closing media's size, from 0 to 1: it passes
    /// 1 (the media lands a little smaller than its bubble) and comes back.
    public static func closeSizeProgress(at t: Double) -> CGFloat {
        guard t > 0 else { return 0 }
        guard t < closeSettleTime else { return 1 }
        let decay = closeSizeDamping * closeSizeOmega
        let damped = closeSizeOmega * (1 - closeSizeDamping * closeSizeDamping).squareRoot()
        return CGFloat(1 - exp(-decay * t) * (cos(damped * t) + (decay - closeSizeKick) / damped * sin(damped * t)))
    }

    /// When a close is at rest: the size spring within 1% of the change
    /// (a point or less), which is after the center's spring has settled.
    public static var closeSettleTime: Double {
        let decay = closeSizeDamping * closeSizeOmega
        let damped = closeSizeOmega * (1 - closeSizeDamping * closeSizeDamping).squareRoot()
        let amplitude = (1 + pow((decay - closeSizeKick) / damped, 2)).squareRoot()
        return max(log(amplitude / 0.01) / decay, settleTime(omega: closeOmega))
    }

    /// How far a critically damped spring still is from its end at `t`, when
    /// it started `remaining` away (signed) and that distance was changing by
    /// `velocity` a second (the finger's own velocity on that axis).
    public static func remaining(_ remaining: CGFloat, velocity: CGFloat, omega: Double, at t: Double) -> CGFloat {
        guard t > 0 else { return remaining }
        let speed = min(maxReleaseSpeed, max(-maxReleaseSpeed, velocity))
        return (remaining + (speed + CGFloat(omega) * remaining) * CGFloat(t)) * CGFloat(exp(-omega * t))
    }

    /// The closing media's frame `t` seconds after the lift: the center
    /// springs from `from`'s to `to`'s with the finger's `velocity`, the size
    /// on the bouncy spring.
    public static func closeFrame(from: CGRect, to: CGRect, velocity: CGPoint = .zero, at t: Double) -> CGRect {
        guard t < closeSettleTime else { return to }
        let x = to.midX + remaining(from.midX - to.midX, velocity: velocity.x, omega: closeOmega, at: t)
        let y = to.midY + remaining(from.midY - to.midY, velocity: velocity.y, omega: closeOmega, at: t)
        let size = closeSizeProgress(at: t)
        let width = max(1, from.width + (to.width - from.width) * size)
        let height = max(1, from.height + (to.height - from.height) * size)
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    /// A drag let go too early springs back to full screen on the close's
    /// own spring, keeping the finger's velocity: `offset` is how far the
    /// media's center is from rest. On the recording a video let go 54 pt
    /// down while moving up 480 pt a second is 42 pt away 1.5 frames later,
    /// 26 pt at 3.5, 15 pt at 5.5, 8 pt at 7.5 and 2 pt at 12.5.
    public static func cancelOffset(_ offset: CGPoint, velocity: CGPoint, at t: Double) -> CGPoint {
        guard t < cancelSettleTime else { return .zero }
        return CGPoint(x: remaining(offset.x, velocity: velocity.x, omega: closeOmega, at: t),
                       y: remaining(offset.y, velocity: velocity.y, omega: closeOmega, at: t))
    }

    /// The share of a cancelled drag's shrink and fade still to undo at `t`.
    public static func cancelRemaining(at t: Double) -> CGFloat {
        guard t < cancelSettleTime else { return 0 }
        return remaining(1, velocity: 0, omega: closeOmega, at: t)
    }

    public static var cancelSettleTime: Double { settleTime(omega: closeOmega) }

    // MARK: Opacity

    /// The opening media's opacity at spring progress `p`: it fades in as it
    /// grows (11%, 22%, 35%, 70% on the first four frames of the recording).
    public static func openOpacity(progress p: CGFloat) -> CGFloat {
        min(1, max(0, p))
    }

    /// The closing media's opacity over a veil of opacity `veil`: the bubble's
    /// content shows as much as the transcript around it does.
    public static func closeOpacity(veil: CGFloat) -> CGFloat {
        min(1, max(0, 1 - veil))
    }

    /// The opening media's opacity on each OS. iOS 26 fades it in as it grows
    /// (Quick Look). On iOS 27 it leaves its bubble opaque, as the system's
    /// zoom showed it there.
    public static func openOpacity(progress p: CGFloat, style: ConversationPhotoViewerLayout.Style) -> CGFloat {
        style == .topBar27 ? 1 : openOpacity(progress: p)
    }

    /// The closing media's opacity on each OS. iOS 26 fades the bubble's
    /// content in with the transcript. On iOS 27 the picture on screen flies
    /// back opaque: faded, Close blanked the screen for its first frames
    /// (the veil is whole there) and the picture only showed again at its
    /// bubble.
    public static func closeOpacity(veil: CGFloat, style: ConversationPhotoViewerLayout.Style) -> CGFloat {
        style == .topBar27 ? 1 : closeOpacity(veil: veil)
    }

    /// How much of the bubble's own content (a video's play button, its
    /// poster over the frame that was playing) an opaque flight shows at
    /// spring progress `p`: all of it at the bubble, none of it full screen.
    public static func bubbleContentOpacity(progress p: CGFloat, opening: Bool) -> CGFloat {
        let share = min(1, max(0, p))
        return opening ? 1 - share : share
    }

    public static func interpolate(_ a: CGRect, _ b: CGRect, _ p: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * p,
            y: a.minY + (b.minY - a.minY) * p,
            width: a.width + (b.width - a.width) * p,
            height: a.height + (b.height - a.height) * p
        )
    }

    /// The flying photo's outline in `rect` (its full frame, tail area
    /// included): a Messages bubble with corner `radius`. When `tailed`, the
    /// tail drops below the body by `iOSTailDrop(radius:)`, so the corners
    /// and the tail grow and shrink together and reach a plain rectangle at
    /// radius 0 (the full-screen photo).
    public static func outline(in rect: CGRect, radius: CGFloat, side: ConversationBubbleGeometry.Side, tailed: Bool) -> CGPath {
        guard radius > 0.01 else { return CGPath(rect: rect, transform: nil) }
        var body = rect
        if tailed { body.size.height = max(0, rect.height - ConversationBubbleGeometry.iOSTailDrop(radius: radius)) }
        return ConversationBubbleGeometry.iOSPath(in: body, side: side, tail: tailed, radius: radius)
    }
}

/// The photo viewer's chrome on each OS.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationPhotoViewerLayout {
    public enum Style: Sendable {
        /// iOS 26: Quick Look's chrome, a "Photo" title with close at the
        /// trailing edge, Reply bottom leading, Share bottom trailing.
        case quickLook26
        /// iOS 27 (a real iPhone): close at the leading edge and Share at the
        /// trailing edge of the top bar, nothing else. The photo flies on
        /// iOS 26's springs, opaque.
        case topBar27
    }

    /// iOS 26 fades the flying media (Quick Look); iOS 27 keeps it opaque.
    public static func flightFades(_ style: Style) -> Bool { style == .quickLook26 }

    /// iOS 26 opens on black with the chrome hidden; a tap shows it.
    public static func opensWithChromeHidden(_ style: Style) -> Bool { style == .quickLook26 }
    public static func showsTitle(_ style: Style) -> Bool { style == .quickLook26 }
    public static func showsReply(_ style: Style) -> Bool { style == .quickLook26 }

    public static let buttonSize: CGFloat = 44
    public static let sideInset: CGFloat = 16

    /// `sides` is the viewer's own side safe-area insets (a Duo's vertical
    /// system bar on one side, zero on a regular iPhone in portrait): the
    /// chrome keeps its distances from the safe band's edges; the photo
    /// itself stays full screen.
    public static func closeFrame(_ style: Style, width: CGFloat, safeTop: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        switch style {
        case .quickLook26:
            return CGRect(x: width - sides.right - sideInset - buttonSize, y: safeTop, width: buttonSize, height: buttonSize)
        case .topBar27:
            return CGRect(x: sides.left + sideInset, y: safeTop + 4, width: buttonSize, height: buttonSize)
        }
    }

    public static func shareFrame(_ style: Style, width: CGFloat, safeTop: CGFloat, bottom: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        switch style {
        case .quickLook26:
            // 48 pt, centered 52 pt above the bottom edge, 28 pt in.
            return CGRect(x: width - sides.right - 28 - 48, y: bottom - 52 - 24, width: 48, height: 48)
        case .topBar27:
            return CGRect(x: width - sides.right - sideInset - buttonSize, y: safeTop + 4, width: buttonSize, height: buttonSize)
        }
    }

    /// iOS 26's centred "Photo" title, 76 pt clear of each side of the band.
    public static func titleFrame(width: CGFloat, safeTop: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        CGRect(x: sides.left + 76, y: safeTop, width: width - sides.left - sides.right - 152, height: 44)
    }

    /// iOS 26's Reply button: 48 pt, 28 pt in from the band's left edge, its centre
    /// 52 pt above the bottom, across from Share. (Messages' capsule there is 111 pt
    /// wide and holds Tapback too, which this viewer leaves out.)
    public static func replyFrame(bottom: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        CGRect(x: sides.left + 28, y: bottom - 52 - 24, width: 48, height: 48)
    }
}
