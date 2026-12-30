#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A status-bar tap's scroll to the top, from the tap until it is over.
///
/// The tap goes to the top of what is loaded and no further. UIKit animates
/// the offset there, and until that animation has run its last frame nothing
/// may land above the reader: a landing page keeps the reader's place by
/// writing the offset, and the animation's next frame writes its own over it
/// (phone, 2026-12-09: the scroll reached the spinner, the page above
/// replaced it, and the transcript went on scrolling into that page). The
/// scroll used to count as over within half a point of the top, with frames
/// of the animation still to come, and the page was asked for right there.
///
/// So the page above is asked for only once the scroll is over, a page
/// already on its way waits for that (`ConversationPageLanding`), and the
/// scroll is over at the first of:
/// - the offset within half a point of the top: the owner stops what the
///   animation has left (under a pixel) before anything else happens;
/// - UIKit's own word (`scrollViewDidScrollToTop`,
///   `scrollViewDidEndScrollingAnimation`) or a finger on the transcript;
/// - `restSeconds` and `restFrames` display frames without movement: an
///   animation that something else cancelled reports nothing, and a scroll
///   that never ended would hold pages and the reader's history back for
///   good.
public struct ConversationScrollToTop: Sendable, Equatable {
    /// How long the offset stays put before the scroll counts as over. The
    /// animation's slowest stretch (its first and last pixels) moves a pixel
    /// in about 0.1 s.
    public static let restSeconds: Double = 0.25
    /// And over how many display frames: a main thread that stalled for that
    /// long shows one frame without movement, not a scroll that stopped.
    public static let restFrames = 3

    public private(set) var isRunning = false
    private var lastOffsetY: CGFloat = 0
    private var lastMovedAt: Double = 0
    private var framesAtRest = 0

    public init() {}

    /// The tap: the scroll starts from `offsetY`.
    public mutating func begin(at now: Double, offsetY: CGFloat) {
        isRunning = true
        lastOffsetY = offsetY
        lastMovedAt = now
        framesAtRest = 0
    }

    public mutating func end() {
        isRunning = false
    }

    /// Whether the running scroll has come to the top of the content.
    public func hasReachedTop(offsetY: CGFloat, topInset: CGFloat) -> Bool {
        isRunning && offsetY <= -topInset + 0.5
    }

    /// A display frame: whether the running scroll has stopped moving.
    public mutating func hasRested(at now: Double, offsetY: CGFloat) -> Bool {
        guard isRunning else { return false }
        if abs(offsetY - lastOffsetY) >= 0.01 {
            lastOffsetY = offsetY
            lastMovedAt = now
            framesAtRest = 0
            return false
        }
        framesAtRest += 1
        return framesAtRest >= Self.restFrames && now - lastMovedAt >= Self.restSeconds
    }
}
