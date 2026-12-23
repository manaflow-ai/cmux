import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Where the line over what came since the reader looked is, for the page, which takes it away once it was seen (webviews
/// metalRows/useUnread.ts): on screen, over it or under it. Told after the first frame it is in, and each that changes that.
@MainActor
final class AgentPaneMetalPageUnread {
    private var row: String?, item = 0
    private var said: String?

    /// The view was given rows, `row` of them with the line.
    func took(_ row: String?) {
        if row != self.row { said = nil }
        self.row = row
    }

    /// Another page, or none, that was told nothing.
    func forget() { took(nil) }

    func drew(_ view: MetalTranscriptNSView, _ pane: AgentPaneView) {
        let document = view.surface.document, viewport = view.surface.viewport
        guard let row else { return }
        if !document.items.indices.contains(item) || document.items[item].id != row {
            guard let now = document.items.firstIndex(where: { $0.id == row }) else { return }
            item = now
        }
        // Its box is a control's 28 around the middle of its 16, which end its row; an opened header has 16 more under it.
        let end = document.itemRange(ofItem: item).upperBound
        let foot = (end < document.blockCount ? document.top(of: end) : document.totalHeight) - viewport.offset
        let middle = foot - (MacAgentPaneMarks.isOpenTitle(document.items[item].title) ? 24 : 8)
        let now = middle + 14 <= 0 ? "above" : middle - 14 >= viewport.height ? "below" : "in"
        guard now != said else { return }
        said = now
        pane.evaluateScript(AgentPaneMetalPageRows.says(["unread": now]))
    }
}
#endif
