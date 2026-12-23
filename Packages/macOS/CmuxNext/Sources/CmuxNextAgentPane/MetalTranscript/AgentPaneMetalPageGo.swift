import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// What the page brings into view while the app draws the transcript: the row a link or a running line names, the line what is new
/// begins at when a chat opens (webviews VirtualTranscript `revealMoves`), a comment's words (`revealAnnotation`), and in Metal only
/// where the page's prompt rail and what is scrolled over the page take its reader (metalRows/moveApp.ts). It comes with a batch, so
/// the rows it opened for that are in the view first.
extension AgentPaneMetalPageBatch {
    nonisolated struct Go: Decodable, Equatable, Sendable {
        /// One of the list's rows, or one of the page's transcript, which is all of the list's that stand for it; none with `by`.
        var row: String?
        /// Only for a reader at the chat's end, who opened it.
        var land: Bool?
        /// Words of that reply (``TranscriptDocument/notable(_:)``), washed for a moment when they are to `flash`.
        var from: Int?
        var to: Int?
        /// And the bubble of the prompt a jump goes to, lit for one.
        var flash: Bool?
        /// The row's top goes that far below the view's, wherever it was; `ride` (``RowRide``): over a glide when it is near.
        var under: Double?
        var ride: String?
        /// The reader scrolls so far, down for more of the chat's end; `glide`: a notch of a mouse's wheel.
        var by: Double?
        var glide: Bool?
        /// The page's own card the wheel is over (``AgentPaneMetalPageLive``), which may be in a box that scrolls first.
        var card: String?

        /// The reader asked for it: they are not going back to where they are.
        var isAsked: Bool { land != true }
    }
}

extension AgentPaneMetalSide {
    /// Puts what `go` names where the page puts it: a row whole in view stays, another goes a third of the way down; a comment's
    /// words go to the middle.
    func show(_ go: AgentPaneMetalPageBatch.Go) {
        if let by = go.by {
            guard let card = go.card else { return view.scroll(by: by, notch: go.glide == true) }
            return rows.live.scroll(by: by, over: card, notch: go.glide == true, in: view)
        }
        guard let row = go.row else { return }
        let surface = view.surface, items = surface.document.items, made = rows.drawnRows
        if let from = go.from, let to = go.to {
            guard from >= 0, from < to else { return }
            return view.showNote(from..<to, inItem: AgentPaneMetalPageNotes.items(of: row), flash: go.flash == true)
        }
        guard go.isAsked || surface.viewport.isEndBound else { return }
        let isIts = { (item: TranscriptItem) in item.id == row || made[item.id]?.row == row }
        guard let first = items.firstIndex(where: isIts), let last = items.lastIndex(where: isIts) else { return }
        if let under = go.under {
            // What the Chief showed its agent stands over the bubble that lights.
            return view.show(item: first, under: under, ride: go.ride.flatMap(RowRide.init), flash: go.flash == true, lights: items[first...last].firstIndex { $0.id == row })
        }
        view.show(row: first...last)
    }
}
#endif
