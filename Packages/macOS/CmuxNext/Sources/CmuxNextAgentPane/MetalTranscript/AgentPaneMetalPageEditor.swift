import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextDesign
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The page's editor of a sent prompt, over the room the Metal view leaves in the bubble's place (metalRows/AppEdit.tsx), or of a
/// reply under an agent's message: the page is told where that is after each frame that moved it, and that it is off screen.
@MainActor
final class AgentPaneMetalPageEditor {
    nonisolated struct Room: Encodable, Equatable { var id: String, x: Double, y: Double, w: Double }

    private var said: Room?

    /// `side`'s view drew a frame in `pane`.
    func drew(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        let view = side.view, document = view.surface.document
        var now: Room?
        for visible in view.surface.lastVisible {
            let item = document.items[Int(document.blocks[visible.index].item)]
            guard item.isRoom, let room = visible.block.rects.first?.rect else { continue }
            let at = AgentPaneMetalPageRows.onPage(room.offsetBy(dx: 0, dy: CGFloat(visible.y)), of: view, in: pane)
            now = Room(id: item.id, x: at[0], y: at[1], w: at[2])
        }
        guard now != said else { return }
        let was = said
        said = now
        pane.evaluateScript(AgentPaneMetalPageRows.says(["editing": now]))
        // Its editor closed (a reply's takes its row along): the page had the keyboard only for that. A turn's Timeline had none: what the
        // page has it for is the reader's own.
        guard now == nil, let was, !was.id.hasSuffix(":timeline"), document.items.first(where: { $0.id == was.id })?.isRoom != true,
              let window = view.window, window.firstResponder === pane.focusTarget else { return }
        FocusRoute(.person, "the page's editor in the transcript closed: back to the transcript it was opened from").moveKeyboard(in: window, to: view)
    }

    /// Another page, or none, that was told nothing.
    func forget() { said = nil }

    /// The prompt whose room `ops` make, take away or make taller: its top stays where it is on screen.
    func taken(by ops: [AgentPaneMetalRecords.Op]) -> String? {
        for case .splice(_, let items) in ops {
            if let item = items.first(where: { $0.isRoom || $0.id == said?.id }) { return item.id }
        }
        return nil
    }
}
#endif
