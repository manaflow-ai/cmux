import Foundation

/// Which viewport the frame on screen shows, by the order Ghostty drew its frames in.
///
/// Ghostty reports a viewport (the scrollbar) as it draws it, and the frame reaches the screen once
/// the GPU is done: a frame drawn before a request can be presented after that request's report. The
/// report then names rows the frame does not show. The number of the frame does not lie: a frame
/// drawn before a viewport was asked for does not show it.
public struct TerminalFrameOrder: Sendable {
    /// Whether the frame on screen shows a viewport. `unsure`: it was drawn right after the request,
    /// and its rows may have been read just before.
    public enum Answer: Equatable, Sendable { case yes, no, unsure }

    /// A viewport asked for: a draw up to `before` does not show it, the second one after `after` does.
    private struct Ask { var row: Int; var before: Int; var after: Int }

    /// The draw number of the frame on screen (Ghostty's count of draws when it was made).
    public private(set) var shown = 0
    /// Draws that carry no number (made on the main thread), at most: the least that Ghostty's
    /// count was seen ahead of the numbers.
    private var unnumbered: Int?
    private var asks: [Ask] = []
    /// Draws up to here show a replay half read.
    private var replayDraws = 0
    private static let kept = 12
    /// A row no scrollback holds: the viewport at the newest rows, which moves on by itself.
    public static let newestRows = Int(Int32.max)
    /// A viewport asked for by a row among the newest ones, and the next one asked for before it was
    /// heard whether it stayed there or moved on with the output: its frames are told by their pixels.
    public static let eitherWay = Int(Int32.max) - 1

    /// How the last viewport asked for by its row went on.
    public enum End: Sendable { case atItsRow, withTheOutput, eitherWay }

    public init() {}

    /// Frames became the screen's since the last call. `sequence`: the number of the last one that has
    /// one (0: none); `onMain`: how many were drawn on the main thread, and whether one of them was the
    /// last; `drawn`: the draws made by now.
    public mutating func presented(sequence: UInt64, onMain: Int, lastOnMain: Bool, drawn: UInt64) {
        let drawn = Int(clamping: drawn)
        if onMain > 0 {
            unnumbered = unnumbered.map { $0 + onMain }
            // The main thread draws the rows read last: a request is not in them for the draw alone.
            for index in asks.indices where asks[index].after != .max { asks[index].after += onMain }
        }
        if sequence > 0 {
            let ahead = drawn - Int(clamping: sequence)
            unnumbered = min(unnumbered ?? ahead, ahead)
        }
        shown = lastOnMain || sequence == 0 ? drawn : Int(clamping: sequence) + (unnumbered ?? 0)
    }

    /// The count of draws without a number is learned again (frames can be lost while the app is away).
    public mutating func forgetCount() { unnumbered = nil }

    /// The viewport at `row` was asked for: `before` draws had been made when the request was sent, and
    /// `after` when Ghostty had taken it (`.max`: it is still to be sent). `corrected`: the last request
    /// went by a number its rows no longer had, and this one goes by the number they have.
    public mutating func asked(row: Int, before: UInt64, after: UInt64, corrected: Bool = false) {
        if let last = asks.last, last.row == row, last.before != .max {
            // Asked for again, it is the viewport Ghostty has: its frames count from the first time.
            if corrected { asks[asks.count - 1].after = Int(clamping: after) }
            return
        }
        asks.removeAll { $0.before == .max }
        asks.append(Ask(row: row, before: Int(clamping: before), after: Int(clamping: after)))
        if asks.count > Self.kept { asks.removeFirst(asks.count - Self.kept) }
    }

    /// The next viewport is about to be asked for. A page dragged down to its end asks by a row, and
    /// Ghostty follows the output from it: the frames of that request are at the newest rows, also the
    /// ones presented once another was made.
    public mutating func lastAskEnded(_ end: End) {
        guard end != .atItsRow, let last = asks.last, last.row < Self.eitherWay else { return }
        asks[asks.count - 1].row = end == .withTheOutput ? Self.newestRows : Self.eitherWay
    }

    /// The replay of a rebuilt mirror is in after `drawn` draws: those show it half read.
    public mutating func replayParsed(drawn: UInt64) { replayDraws = Int(clamping: drawn) }

    /// The rows were renumbered from anew (a rebuilt mirror): earlier requests name other rows.
    public mutating func forgetAsks() { asks = [] }

    /// Every row's number changed by `count` (a prune).
    public mutating func shiftRows(by count: Int) {
        for index in asks.indices where asks[index].row < Self.eitherWay { asks[index].row = max(0, asks[index].row + count) }
    }

    /// The viewports the frame on screen can show: the one it shows for all that is known (nil: it
    /// was drawn before any was), and the ones asked for since that its draw may have read. Nil:
    /// nothing was asked for, and the frame is not from inside a replay.
    public var viewports: (known: Int?, possible: [Int])? {
        if shown <= replayDraws { return (nil, []) }
        guard !asks.isEmpty else { return nil }
        let known = asks.last { shown - 1 > $0.after }?.row
        return (known, asks.filter { shown > $0.before && shown - 1 <= $0.after && $0.row != known }.map(\.row))
    }

    /// Whether a viewport of this row was asked for.
    public func wasAsked(for row: Int) -> Bool { asks.contains { $0.row == row } }

    /// Whether the frame on screen shows the viewport at `row`; nil: that one was never asked for
    /// (Ghostty's own, at the newest rows).
    public func shows(viewportAt row: Int) -> Answer? {
        guard let viewports, wasAsked(for: row),
              !([viewports.known].compactMap { $0 } + viewports.possible).contains(where: { $0 >= Self.eitherWay }) else { return nil }
        if viewports.possible.isEmpty { return viewports.known == row ? .yes : .no }
        return viewports.known == row || viewports.possible.contains(row) ? .unsure : .no
    }
}
