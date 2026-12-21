import CoreGraphics

/// How far below the top of the page the oldest row is drawn while UIKit has the page bounced past it.
///
/// After a fling UIKit carries the page past the edge and brings it back, and above the oldest row
/// there is nothing to draw. Measured on this screen, flings arriving at 4,600 to 11,200 pt/s: the
/// oldest row 298 to 459 pt below the top of a 608 pt band, for 0.4 s. In a recording of a phone
/// (Aziz, 2026-12-17) it left the page altogether after quick repeated flicks, and the page was
/// background from top to bottom for 1.3 s.
///
/// The bounce stays UIKit's: its timing, its curve and a finger's rubber band. Only how far the
/// rows are drawn from the edge is bounded. Up to `free` of the band the rows are where UIKit has
/// them; past it they approach `limit` of the band and never reach it, with no step in speed where
/// the two meet.
public struct TerminalTopBounce: Sendable {
    /// The share of the band a bounce covers as UIKit moves it.
    public var free: CGFloat
    /// The share of the band the oldest row never passes.
    public var limit: CGFloat

    public init(free: CGFloat = 0.25, limit: CGFloat = 0.45) {
        self.free = free
        self.limit = limit
    }

    /// Points below the band's top the oldest row is drawn at, for a page `overshoot` points past it.
    public func shown(_ overshoot: CGFloat, band: CGFloat) -> CGFloat {
        guard overshoot > 0, band > 0 else { return max(0, overshoot) }
        let free = band * self.free
        guard overshoot > free else { return overshoot }
        let room = band * (limit - self.free)
        let past = overshoot - free
        return free + room * past / (past + room)
    }

    /// How far up the rows are drawn from where UIKit has them.
    public func lift(_ overshoot: CGFloat, band: CGFloat) -> CGFloat {
        max(0, overshoot - shown(overshoot, band: band))
    }

    /// The overshoot that draws the oldest row `shown` points below the band's top: `shown`'s inverse
    /// (negative where that row is above the top).
    public func overshoot(shown: CGFloat, band: CGFloat) -> CGFloat {
        let free = band * self.free
        guard band > 0, shown > free else { return shown }
        let room = band * (limit - self.free)
        let past = min(shown - free, room * 0.999)
        return free + room * past / (room - past)
    }
}
