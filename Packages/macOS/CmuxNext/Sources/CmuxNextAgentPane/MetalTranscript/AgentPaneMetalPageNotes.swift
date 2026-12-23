import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextSettings
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The comments on replies' words ("Add to chat") while the app draws the transcript: the page keeps them, numbers them and has their
/// editor (webviews metalRows/AppNotes.tsx); the app draws the marks and the button on a selection, and tells the page what the
/// reader did with those and where the words of the open one are.
extension AgentPaneMetalPageBatch {
    /// All the comments there are, and the words of the button (none: there is no button).
    nonisolated struct Notes: Decodable, Equatable, Sendable {
        struct Note: Decodable, Equatable, Sendable {
            var id: String
            /// What its mark says, and what VoiceOver reads for that.
            var n: String
            var label: String
            /// The reply it is on, and which of that one's words, from and to (``TranscriptDocument/notable(_:)``).
            var row: String
            var from: Int
            var to: Int
            var text: String?
            var open: Bool?

            var drawn: TranscriptNote {
                TranscriptNote(id: id, number: n, label: label, items: AgentPaneMetalPageNotes.items(of: row), words: from..<max(from, to), comment: text,
                               isOpen: open == true)
            }
        }

        var add: String
        var list: [Note]

        static let none = Notes(add: "", list: [])
    }
}

@MainActor
final class AgentPaneMetalPageNotes {
    /// Where the open one's words are, in the page's pixels: a box for each line of them, the middle of its mark, the lines near them,
    /// the view's top and bottom and its sides, and the top of the transcript, which moves as it scrolls.
    nonisolated struct Place: Encodable, Equatable {
        var id: String, sel: [Double], mark: [Double], lines: [[Double]], band: [Double], side: [Double], origin: Double
    }

    private nonisolated struct Added: Encodable { var id: String, from: Int, to: Int, text: String }
    private nonisolated struct Pressed: Encodable { var id: String, press = true }
    private nonisolated struct Aside: Encodable { var on: String, id: String? }

    private var said: Place?

    /// The names reply `row` can have among the drawn rows: a copy folded away goes by one of its own (webviews `turns.ts` `FOLDED`).
    nonisolated static func items(of row: String) -> [String] { [row, row + folded] }
    private nonisolated static let folded = ":fold"

    /// The page's comments changed.
    func took(_ notes: AgentPaneMetalPageBatch.Notes, _ side: AgentPaneMetalSide) {
        side.view.onNote = { [weak self, weak side] event in
            guard let self, let side, let pane = side.pane else { return }
            self.did(event, side, pane)
        }
        side.view.setNotes(notes.list.map(\.drawn), button: notes.add)
    }

    /// Another page, or none, that was told nothing.
    func forget(_ view: MetalTranscriptNSView?) {
        said = nil
        view?.setNotes([], button: "")
    }

    /// `side`'s view drew a frame in `pane`: the editor goes where the open one's words went, and is not seen while they are not.
    func drew(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        let view = side.view, viewport = view.surface.viewport
        guard side.isSolo else { return }
        let now = view.surface.notes.open.map { open in
            let at = { (rect: CGRect) in AgentPaneMetalPageRows.onPage(rect, of: view, in: pane) }
            let shown = at(CGRect(x: 0, y: 0, width: view.bounds.width / view.zoom, height: viewport.height))
            return Place(id: open.id, sel: at(open.place.box), mark: Array(at(CGRect(origin: open.mark, size: .zero)).prefix(2)), lines: open.place.lines.map(at),
                         band: [shown[1], shown[1] + shown[3]], side: [shown[0], shown[0] + shown[2]], origin: at(CGRect(x: 0, y: -viewport.offset, width: 0, height: 0))[1])
        }
        guard now != said else { return }
        said = now
        pane.evaluateScript(AgentPaneMetalPageRows.says(["noted": now]))
    }

    /// The page shows a comment's words (webviews `revealAnnotation`).
    static func show(_ asked: JSONValue, in view: MetalTranscriptNSView?) {
        guard let row = asked["row"]?.stringValue, let from = asked["from"]?.doubleValue, let to = asked["to"]?.doubleValue, from >= 0, from < to, to < 1e9 else { return }
        view?.showNote(Int(from)..<Int(to), inItem: items(of: row), flash: asked["flash"]?.boolValue == true)
    }

    private func did(_ event: TranscriptNoteEvent, _ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        switch event {
        case .add(let words, let text):
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            let row = side.rows.drawnRows[words.id]?.row ?? words.id, id = row.hasSuffix(Self.folded) ? String(row.dropLast(Self.folded.count)) : row
            pane.evaluateScript(AgentPaneMetalPageRows.says(["annotate": Added(id: id, from: words.words.lowerBound, to: words.words.upperBound, text: text)]))
            // Its editor opens with the page's keyboard.
            pane.focusChat()
        case .open(let id):
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            pane.evaluateScript(AgentPaneMetalPageRows.says(["note": Pressed(id: id)]))
            pane.focusChat()
        case .pressed(let item, let mark):
            // The editor closes, or stays, by where the press was, which the page did not see.
            let surface = side.view.surface
            guard surface.notes.notes.contains(where: \.isOpen) else { return }
            let isReply = item.flatMap { id in surface.document.items.first { $0.id == id } }.map(surface.document.presenter.takesNotes) == true
            pane.evaluateScript(AgentPaneMetalPageRows.says(["noteAside": Aside(on: mark != nil ? "mark" : isReply ? "reply" : "other", id: mark)]))
        }
    }
}
#endif
