import CoreGraphics

/// How far below the top of the page the oldest row is drawn while UIKit has the page bounced past it.
///
/// UIKit's bounce after a fling grows with the speed the page arrives at the edge. Measured on this
/// screen: about 330 pt at 6,700 pt/s and 450 pt at 11,000 pt/s, so more than the page itself at the
/// 19,000 pt/s and over of quick repeated flicks. The page was then background from top to bottom
/// until the bounce came back, and for as long as a finger that landed during it held it there
/// (Aziz, 2026-12-17: 1.3 s of an empty page above a session's first row).
///
/// The bounce stays UIKit's: its timing, its curve and a finger's rubber band. Only how far the
/// rows are drawn from the edge is bounded. Up to `free` of the band the rows are where UIKit has
/// them; past it they approach `limit` of the band and never reach it, with no step in speed where
/// the two meet.
public enum TerminalTopBounce {
    /// The share of the band a bounce covers as UIKit moves it.
    public static let free: CGFloat = 0.25
    /// The share of the band the oldest row never passes.
    public static let limit: CGFloat = 0.45

    /// Points below the band's top the oldest row is drawn at, for a page `overshoot` points past it.
    public static func shown(_ overshoot: CGFloat, band: CGFloat) -> CGFloat {
        guard overshoot > 0, band > 0 else { return max(0, overshoot) }
        let free = band * Self.free
        guard overshoot > free else { return overshoot }
        let room = band * (Self.limit - Self.free)
        let past = overshoot - free
        return free + room * past / (past + room)
    }

    /// How far up the rows are drawn from where UIKit has them.
    public static func lift(_ overshoot: CGFloat, band: CGFloat) -> CGFloat {
        max(0, overshoot - shown(overshoot, band: band))
    }
}
