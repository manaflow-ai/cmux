import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation

/// The current match's way into view: the view moves for a step of the reader's in Find, and keeps the match in view while what
/// holds it opens and is laid out, until the reader moves the view themselves (webviews `useListFind`).
struct FindSeek {
    var step: String
    /// ``TranscriptViewport/readerMoves`` as the step was taken.
    var moves: Int
    /// When the match counts as shown; nil until it is drawn.
    var ends: Double?
    /// Whether the view went to the match's row, which it does once: from there on only the match is kept in view.
    var placed = false
}

extension TranscriptSurface {
    /// How long a match is kept in view once it is there (`FIND_REVEAL_MS`).
    private static let hold = 0.6

    /// Marks what `find` looks for, and brings its current match into view when the reader stepped to it; nil: Find closed.
    public func setFind(_ find: TranscriptFind?) {
        let before = finder.find
        guard finder.set(find) else { return }
        needsDraw = true
        guard let find else { seeking = nil; return }
        if find.step != before?.step {
            seeking = FindSeek(step: find.step, moves: viewport.readerMoves)
        } else if find.current != before?.current, let current = seeking {
            // What holds the match opened: it stands in other rows now.
            seeking = FindSeek(step: current.step, moves: current.moves)
        }
    }

    /// Before a frame: the match the reader stepped to is in it, wherever the rows around it went.
    func showMatch(now: Double = ProcessInfo.processInfo.systemUptime) {
        // Past its time the step is kept: rows that open for its match later than that start it again.
        guard let seek = seeking, viewport.height > 0, viewport.readerMoves == seek.moves, seek.ends.map({ now < $0 }) ?? true else { return }
        if !seek.placed, let row = finder.row {
            viewport.show(row: row)
            seeking?.placed = true
        }
        guard let match = finder.match else { return }
        let rects = document.laidBlock(match.block).block.markRects(match.range)
        guard let first = rects.first else { return }
        let whole = rects.dropFirst().reduce(first) { $0.union($1) }
        let moved = viewport.show(Double(whole.minY)...Double(whole.maxY), ofBlock: match.block)
        if moved || seek.ends == nil { seeking?.ends = now + Self.hold }
    }
}
