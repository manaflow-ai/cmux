import Foundation

/// The part of the main thread a background drawing loop may take: after a drawing that took `c`
/// seconds it rests `c * (1 - share) / share` before the next. A grid card's picture of a whole
/// agent chat is 85 to 125 ms; drawn back to back (one per display frame while the grid rested,
/// and twelve streaming chats each asking again with every token) they took 11.4 s of 15 s of the
/// main thread in the 150-tab bench (2026-12-20), and every tap waited behind one.
///
/// Times are seconds on the media clock.
public struct DrawingDuty: Equatable, Sendable {
    /// The most of the main thread the loop takes over time, in (0, 1]; 1 never rests.
    public let share: Double
    private(set) var restUntil: Double = -.infinity

    public init(share: Double) {
        self.share = min(1, max(0.01, share))
    }

    /// Whether a drawing may start at `now`.
    public func allows(now: Double) -> Bool { now >= restUntil }

    /// A drawing ran from `start` to `end`.
    public mutating func drew(from start: Double, to end: Double) {
        let cost = max(0, end - start)
        restUntil = end + cost * (1 - share) / share
    }
}
