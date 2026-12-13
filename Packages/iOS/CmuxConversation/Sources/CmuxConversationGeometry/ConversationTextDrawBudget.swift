/// How many rows' text one turn of the main thread draws while the
/// transcript moves.
///
/// A row's text is drawn in the display frame that first shows the row.
/// A reader scrolling brings in a row or two a frame. A jump brings in a
/// whole screen of rows at once: a status-bar tap, a jump to the newest
/// message, a page that lands under a reader at the edge of what is loaded.
/// That frame made the screen's cells and drew every one's text, and each
/// drawing waits for the one before it to reach its layer. On the Chief
/// bench's status-bar tap the frame in which the scroll begins held the
/// display for 45 to 283 ms (iOS 27.2 simulator, 2026-12-12), 28 to 46 ms
/// of it waiting inside the system's drawing.
///
/// So while the transcript moves, a turn draws the text of its first
/// `alwaysDrawn` rows whatever else it did, and of further rows only while
/// less than `frameShare` of a display frame has passed since the turn
/// began. The rows put off are drawn in the next display frame under the
/// same rule, until none is left. A send, a reply that streams and a
/// reader's scroll do not reach the limit: they draw a row or two a frame.
///
/// A transcript at rest draws everything at once, as before: a
/// conversation that opens, or one that changes its text size, shows its
/// rows complete in their first frame.
public struct ConversationTextDrawBudget: Sendable, Equatable {
    /// The rows whose text a turn draws whatever time has passed.
    public static let alwaysDrawn = 2
    /// The share of a display frame after which a turn puts further rows off.
    public static let frameShare = 0.5
    /// How long after its last movement the transcript still counts as moving, in seconds.
    public static let movingSeconds = 0.25

    /// When the turn of the main thread now running began, in seconds.
    private var turnStart: Double?
    /// When the transcript last moved, in seconds.
    private var lastMoved: Double?
    /// The rows whose text this turn has drawn.
    public private(set) var drawn = 0
    /// The rows this turn put off.
    public private(set) var putOff = 0

    public init() {}

    /// A turn of the main thread began.
    public mutating func beginTurn(at now: Double) {
        turnStart = now
        drawn = 0
        putOff = 0
    }

    /// The transcript scrolled, by a finger, an animation or a jump.
    public mutating func transcriptMoved(at now: Double) {
        lastMoved = now
    }

    /// Whether the transcript counts as moving at `now`.
    public func isMoving(at now: Double) -> Bool {
        lastMoved.map { now - $0 < Self.movingSeconds } ?? false
    }

    /// Whether a row's text is drawn now. `frameDuration`: one display
    /// frame of the screen, in seconds. False: the row waits for the next
    /// display frame.
    public mutating func admits(at now: Double, frameDuration: Double) -> Bool {
        let spent = turnStart.map { now - $0 } ?? 0
        if !isMoving(at: now) || drawn < Self.alwaysDrawn || spent < frameDuration * Self.frameShare {
            drawn += 1
            return true
        }
        putOff += 1
        return false
    }
}
