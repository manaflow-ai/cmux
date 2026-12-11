public import CoreGraphics
import Foundation

/// Measures the rule a chat keeps while it opens (I36, Aziz 2026-12-03: "when the GUI chat opens it
/// oscillates vertically, and gives me a headache"): its first frame is drawn where it rests, and
/// nothing moves after the content appears. The newest row on screen is followed frame by frame in
/// its page's own coordinates (a push slides the page sideways and a zoom scales it; neither moves a
/// row within the page), for a few seconds after a chat appears.
///
/// A frame is not judged while something the reader did moves the transcript: a finger on it, the
/// keyboard moving, or the composer's top edge moving (the transcript then rides the composer,
/// `ChatBottomPin`). The frame after one of those starts afresh. Nor is a frame in which the content's
/// height changed: a streamed row that grows, or a new one, moves the rows above by its own height
/// while the reader follows the newest row, which is the follow, not a shake. What is judged is a row
/// that moves while the content under it stays the same size (I58, Aziz 2026-12-04: "a lot of the
/// time the gui ui shakes near the bottom").
///
/// The same meter with no window (`window: .infinity`) judges every frame a chat shows.
public struct ChatOpenStillMeter: Sendable {
    /// How long after a chat appears its frames are judged by default, in seconds.
    public static let window: Double = 3
    /// How far a row may move in one frame before it counts (0.5 pt).
    public static let tolerance: CGFloat = 0.5

    /// Chats that appeared.
    public private(set) var opens = 0
    /// Frames judged: the same row drawn in two frames in a row, nothing else moving.
    public private(set) var frames = 0
    /// Judged frames in which the row moved within its page.
    public private(set) var moves = 0
    /// The largest of those moves, in points.
    public private(set) var largest: CGFloat = 0
    /// The rows' total travel over the judged frames, in points (a move and its way back both count).
    public private(set) var travel: CGFloat = 0
    /// The latest moves, `seconds after the open:step`.
    public private(set) var log: [String] = []
    /// How long after a chat appears its frames are judged, in seconds.
    public let judged: Double
    private var openedAt: Double?
    private var last: (row: Int, y: CGFloat, content: CGFloat)?

    public init(window: Double = ChatOpenStillMeter.window) {
        judged = window
    }

    /// A chat appeared at `time` (seconds).
    public mutating func open(at time: Double) {
        opens += 1
        openedAt = time
        last = nil
    }

    /// No chat shows.
    public mutating func close() {
        openedAt = nil
        last = nil
    }

    /// One drawn frame of the chat on screen.
    /// - Parameters:
    ///   - time: the frame's time, seconds.
    ///   - row: the newest row drawn (an index that names it while rows are not inserted above it).
    ///   - y: that row's top in its page's own coordinates.
    ///   - content: the transcript's content height (nil: not known, never compared).
    ///   - still: false while a finger, the keyboard or the composer moves the transcript.
    public mutating func add(time: Double, row: Int?, y: CGFloat?, content: CGFloat? = nil, still: Bool) {
        guard let openedAt, time - openedAt <= judged, still, let row, let y else {
            last = nil
            return
        }
        let height = content ?? -1
        defer { last = (row, y, height) }
        guard let last, last.row == row, abs(last.content - height) <= Self.tolerance else { return }
        frames += 1
        let step = y - last.y
        guard abs(step) > Self.tolerance else { return }
        moves += 1
        largest = max(largest, abs(step))
        travel += abs(step)
        log.append("\((time - openedAt).formatted2):\(step.formatted1)")
        if log.count > 8 { log.removeFirst(log.count - 8) }
    }

    public mutating func reset() { self = ChatOpenStillMeter(window: judged) }
}

private extension Double {
    var formatted2: String { String(format: "%.2f", self) }
}

private extension CGFloat {
    var formatted1: String { String(format: "%+.1f", Double(self)) }
}

#if DEBUG
/// DEBUG: what the chat transcripts did to their own position (an inset, an offset, a layout
/// adjustment), told to whoever listens: `-cmux-mobile-kbd-pin-trace` writes each line beside the
/// frame it was drawn in, so a row that moves on open names its writer.
@MainActor
public enum ChatMotionLog {
    public static var sink: (@MainActor (String) -> Void)?
    /// The reader's row in the transcript on screen and where it is under the header (`<id>@<y>`),
    /// from the chat's shift recorder while it runs: the pin trace's probe carries it (`rr=`), so a
    /// UI test can say whether a reader is where they were after a tab, the grid or the background.
    public static var reader: (@MainActor () -> String?)?

    public static func note(_ line: @autoclosure () -> String) {
        guard let sink else { return }
        sink(line())
    }

    /// Whether anyone listens (a caller skips its own bookkeeping when not).
    public static var isOn: Bool { sink != nil }

    /// The frames that called the caller, nearest first: each as `image:symbol`, without the
    /// address or the offset into the symbol (Swift symbols stay mangled; `swift demangle` reads them).
    public static func callers(skip: Int = 2, count: Int = 8) -> String {
        Thread.callStackSymbols.dropFirst(skip).prefix(count).map { line -> String in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count > 3 else { return String(line) }
            var symbol = parts.dropFirst(3).joined(separator: " ")
            if let plus = symbol.range(of: " + ", options: .backwards) { symbol = String(symbol[..<plus.lowerBound]) }
            return "\(parts[1]):\(symbol)"
        }.joined(separator: " < ")
    }
}
#endif
