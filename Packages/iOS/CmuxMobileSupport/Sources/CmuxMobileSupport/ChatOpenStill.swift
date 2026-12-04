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
/// `ChatBottomPin`). The frame after one of those starts afresh.
public struct ChatOpenStillMeter: Sendable {
    /// How long after a chat appears its frames are judged, in seconds.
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
    private var openedAt: Double?
    private var last: (row: Int, y: CGFloat)?

    public init() {}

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
    ///   - still: false while a finger, the keyboard or the composer moves the transcript.
    public mutating func add(time: Double, row: Int?, y: CGFloat?, still: Bool) {
        guard let openedAt, time - openedAt <= Self.window, still, let row, let y else {
            last = nil
            return
        }
        defer { last = (row, y) }
        guard let last, last.row == row else { return }
        frames += 1
        let step = y - last.y
        guard abs(step) > Self.tolerance else { return }
        moves += 1
        largest = max(largest, abs(step))
        travel += abs(step)
        log.append("\((time - openedAt).formatted2):\(step.formatted1)")
        if log.count > 8 { log.removeFirst(log.count - 8) }
    }

    public mutating func reset() { self = ChatOpenStillMeter() }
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

    public static func note(_ line: @autoclosure () -> String) {
        guard let sink else { return }
        sink(line())
    }
}
#endif
