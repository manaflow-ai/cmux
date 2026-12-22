import Foundation

/// Whether the person is touching the screen or just did: work that holds the main thread for
/// longer than a frame (a card's picture of a whole chat page, 85 to 125 ms; a dock still, 80 to
/// 190 ms) waits for a quiet moment. Drawn while the person acts, it stood between a tap and its
/// response: a Done or a card tapped on the resting grid waited behind a picture in progress
/// (32 ms on average, up to 125; the 150-tab bench's profile, 2026-12-20).
///
/// Times are seconds on the media clock (`CACurrentMediaTime`).
public struct TouchQuiet: Equatable, Sendable {
    /// How long after the last touch ended the screen counts as quiet: past a tap's own
    /// transition (a zoom lands in about 0.6 s) and the pause a person takes before the next tap
    /// in a run of them (a grid opened, looked at, a card tapped).
    public static let settle = 1.5

    private(set) var down = 0
    private(set) var lastTouch: Double = -.infinity

    public init() {}

    /// A touch came down at `time`.
    public mutating func began(at time: Double) {
        down += 1
        lastTouch = max(lastTouch, time)
    }

    /// A touch lifted or was cancelled at `time`.
    public mutating func ended(at time: Double) {
        down = max(0, down - 1)
        lastTouch = max(lastTouch, time)
    }

    /// No touch is down, and none ended within `settle` of `now`.
    public func isQuiet(now: Double) -> Bool {
        down == 0 && now - lastTouch >= Self.settle
    }

    /// When the screen is quiet next, if no touch comes: nil while a touch is down.
    public func quietAt() -> Double? {
        down == 0 ? lastTouch + Self.settle : nil
    }
}
