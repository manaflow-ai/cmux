import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// What the page brings into view while the app draws the transcript: the row a link or a running line names, the line what is new
/// begins at when a chat opens (webviews VirtualTranscript `revealMoves`), a comment's words (`revealAnnotation`). It comes with a
/// batch, so the rows it opened for that are in the view first.
extension AgentPaneMetalPageBatch {
    nonisolated struct Go: Decodable, Equatable, Sendable {
        /// One of the list's rows, or one of the page's transcript, which is all of the list's that stand for it.
        var row: String
        /// Only for a reader at the chat's end, who opened it.
        var land: Bool?
        /// Words of that reply (``TranscriptDocument/notable(_:)``), washed for a moment when they are to `flash`.
        var from: Int?
        var to: Int?
        var flash: Bool?

        /// The reader asked for it: they are not going back to where they are.
        var isAsked: Bool { land != true }
    }
}

extension AgentPaneMetalSide {
    /// Puts what `go` names where the page puts it: a row whole in view stays, another goes a third of the way down; a comment's
    /// words go to the middle.
    func show(_ go: AgentPaneMetalPageBatch.Go) {
        let surface = view.surface, items = surface.document.items, made = rows.drawnRows
        if let from = go.from, let to = go.to {
            guard from >= 0, from < to else { return }
            return view.showNote(from..<to, inItem: AgentPaneMetalPageNotes.items(of: go.row), flash: go.flash == true)
        }
        guard go.isAsked || surface.viewport.isEndBound else { return }
        let isIts = { (item: TranscriptItem) in item.id == go.row || made[item.id]?.row == go.row }
        guard let first = items.firstIndex(where: isIts), let last = items.lastIndex(where: isIts) else { return }
        view.show(row: first...last)
    }
}
#endif
