import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Find in Chat while the app draws the transcript: the page finds the matches, picks the one the reader is on and opens what
/// hides it, as it does for its own transcript, and tells the app what to mark and where to go (webviews metalRows/find.ts).
extension AgentPaneMetalPageBatch {
    /// What the page's Find looks for; an empty `q`: Find is closed.
    nonisolated struct Find: Decodable, Equatable, Sendable {
        var q: String
        /// The step the reader took to the current match: another one moves the view.
        var step: String?
        /// The first and the last drawn row that hold the current match; none while what hides it has not opened.
        var rows: [String]?
        /// Which of the matches drawn in them it is.
        var nth: Int?
        /// The theme's colours of a match, the current match and its letters: red, green and blue to 255, then the alpha to 1.
        var colors: [[Double]]?

        static let closed = Find(q: "")

        var look: TranscriptFind? {
            let colors = (colors ?? []).compactMap { color in
                color.count == 4 ? RGBA(Float(color[0] / 255), Float(color[1] / 255), Float(color[2] / 255), Float(color[3])) : nil
            }
            guard !q.isEmpty, colors.count == 3 else { return nil }
            let current = rows.flatMap { rows in rows.first.map { TranscriptFind.Current(first: $0, last: rows.last ?? $0, nth: nth ?? 0) } }
            return TranscriptFind(words: q, current: current, step: step ?? "", colors: .init(match: colors[0], current: colors[1], ink: colors[2]))
        }
    }
}

/// Tells the page which row the reader is on, the last one in view, once the view comes to rest on another: Find starts from it
/// (webviews chatFind.ts `initialMatchIndex`), and the page's own transcript is not where the reader is.
@MainActor
final class AgentPaneMetalReaderRow {
    private static let rest: Duration = .milliseconds(120)
    private let rests = DemandTimer(owner: "agent-pane.metal.reader-row")
    private var told: String?, next: String?

    /// A frame drew `viewport`; `tell` takes the row once the view rests on it.
    func drew(_ viewport: TranscriptViewport, tell: @escaping @MainActor (String) -> Void) {
        let document = viewport.document
        guard let last = viewport.lastFrameVisible.last(where: { $0.y < viewport.height }), last.index < document.blockCount else { return }
        let row = document.items[Int(document.blocks[last.index].item)].id
        guard row != next ?? told else { return }
        next = row
        rests.schedule(after: Self.rest) { @MainActor [weak self] in
            guard let self, let next = self.next else { return }
            (self.told, self.next) = (next, nil)
            tell(next)
        }
    }

    /// The page has another list, which was told of no row.
    func forget() {
        rests.cancel()
        (told, next) = (nil, nil)
    }
}
#endif
