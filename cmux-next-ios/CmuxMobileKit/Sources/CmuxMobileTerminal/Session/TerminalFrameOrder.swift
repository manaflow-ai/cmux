import Foundation

/// Which viewport the frame on screen shows, by the order Ghostty drew its frames in.
///
/// Ghostty reports a viewport (the scrollbar) as it draws it, and the frame reaches the screen once
/// the GPU is done: a frame drawn before a request can be presented after that request's report. The
/// report then names rows the frame does not show. The number of the frame does not lie: a frame
/// drawn before a viewport was asked for does not show it.
public struct TerminalFrameOrder: Sendable {
    /// Whether the frame on screen shows a viewport. `unsure`: it was the first one drawn after the
    /// request, and its rows may have been read just before.
    public enum Answer: Equatable, Sendable { case yes, no, unsure }

    /// The draw number of the frame on screen (Ghostty's count of draws when it was made).
    public private(set) var shown = 0
    /// Draws that carry no number (made on the main thread), at most: the least that Ghostty's
    /// count was seen ahead of the numbers.
    private var unnumbered: Int?
    /// The viewports asked for, oldest first, each with the draws made by then.
    private var asks: [(row: Int, drawn: Int)] = []
    private static let kept = 12
    /// A row no scrollback holds: the viewport at the newest rows, which moves on by itself.
    public static let newestRows = Int(Int32.max)

    public init() {}

    /// A frame became the screen's: its number (0: drawn on the main thread, just now) and the draws made by now.
    public mutating func presented(sequence: UInt64, drawn: UInt64) {
        let drawn = Int(clamping: drawn)
        guard sequence > 0 else {
            shown = drawn
            unnumbered = nil
            return
        }
        let ahead = drawn - Int(clamping: sequence)
        let least = min(unnumbered ?? ahead, ahead)
        unnumbered = least
        shown = Int(clamping: sequence) + least
    }

    /// The viewport at `row` was asked for after `drawn` draws (`.max`: it is still to be sent).
    public mutating func asked(row: Int, drawn: UInt64) {
        // Asked for again, it is the viewport Ghostty has: its frames count from the first time.
        if let last = asks.last, last.row == row, last.drawn != .max { return }
        asks.removeAll { $0.drawn == .max }
        asks.append((row, Int(clamping: drawn)))
        if asks.count > Self.kept { asks.removeFirst(asks.count - Self.kept) }
    }

    /// The rows were renumbered from anew (a rebuilt mirror): earlier requests name other rows.
    public mutating func forgetAsks() { asks = [] }

    /// Every row's number changed by `count` (a prune).
    public mutating func shiftRows(by count: Int) {
        asks = asks.map { ($0.row == Self.newestRows ? $0.row : max(0, $0.row + count), $0.drawn) }
    }

    /// Whether the frame on screen shows the viewport at `row`; nil: that one was never asked for
    /// (Ghostty's own, at the newest rows).
    public func shows(viewportAt row: Int) -> Answer? {
        // The last request sent before the draw before this one, and those the draw may have missed.
        let known = asks.last { $0.drawn < shown - 1 }?.row
        let missed = asks.filter { $0.drawn == shown - 1 }.map(\.row)
        guard known != Self.newestRows, asks.contains(where: { $0.row == row }) else { return nil }
        guard known == row else { return missed.contains(row) ? .unsure : .no }
        return missed.allSatisfy { $0 == row } ? .yes : .unsure
    }
}
