import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The page's Reply chip by what is selected in the Metal view (metalRows/AppReply.tsx): the page draws and places it, as over a
/// selection of its own, and is told what is selected and where after each frame that changed it.
@MainActor
final class AgentPaneMetalPageReplyChip {
    /// `rects`: the first selected line and the last. `lines`: all the words on screen, which the chip never covers.
    nonisolated struct Selected: Encodable, Equatable {
        var id: String, text: String, rects: [[Double]], backward: Bool?, column: [Double], lines: [[Double]]
    }

    private var said: Selected?
    /// What the selection reads as, kept while it is the same.
    private var words: (of: TranscriptSelection, text: String)?

    /// `side`'s view drew a frame in `pane`.
    func drew(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        let now = selected(side, pane)
        guard now != said else { return }
        said = now
        pane.evaluateScript(AgentPaneMetalPageRows.says(["selected": now]))
    }

    /// Another page, or none, that was told nothing.
    func forget() { said = nil }

    private func selected(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) -> Selected? {
        // Beside its transcript the page has one of its own.
        let view = side.view, surface = view.surface
        guard side.isSolo, side.rows.owns, view.selectionRests, let selection = surface.selection,
              let place = surface.viewport.place(of: selection, on: surface.lastVisible) else { return nil }
        if words?.of.anchor != selection.anchor || words?.of.focus != selection.focus { words = (selection, selection.text(in: surface.document)) }
        guard let text = words?.text, text.contains(where: { !$0.isWhitespace }) else { return nil }
        let onPage = { (rect: CGRect) in AgentPaneMetalPageRows.onPage(rect, of: view, in: pane) }
        let column = onPage(CGRect(x: place.column.lowerBound, y: 0, width: place.column.upperBound - place.column.lowerBound, height: 1))
        return Selected(id: place.item, text: text, rects: (place.first == place.last ? [place.first] : [place.first, place.last]).map(onPage),
                        backward: place.backward ? true : nil, column: [column[0], column[0] + column[2]], lines: place.lines.map(onPage))
    }
}
#endif
