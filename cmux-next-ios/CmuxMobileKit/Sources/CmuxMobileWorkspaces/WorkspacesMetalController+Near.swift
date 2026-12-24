// The Metal Workspaces list's rows near the screen: converted ahead of it, the rest held `pending`.
#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation

extension WorkspacesMetalController {
    /// The places of the rows to have converted: from two screens above the viewport to three below (the engine
    /// draws a screen past either edge, `overscan`). Before the list has a size: its first 120 rows.
    func nearWindow() -> Range<Int> {
        guard let engine = list?.engine, engine.viewportHeight > 0, !engine.items.isEmpty else { return 0..<120 }
        let screen = engine.viewportHeight
        return engine.indices(above: screen * 2, below: screen * 3)
    }

    /// Converts the `pending` rows that came near the screen (a scroll, an apply, a new size), before they are drawn.
    func realizeNearRows() {
        guard let list, !snapshots.pending.isEmpty else { return }
        let engine = list.engine
        let items = engine.items
        var ids: [String] = []
        for index in nearWindow() where index < items.count {
            let id = items[index].row.id
            if snapshots.pending.contains(id) { ids.append(id) }
        }
        guard !ids.isEmpty else { return }
        let rows = timed("ws.metal.realize") {
            snapshots.realize(ids, items: self.items, now: SurfaceMinuteClock.workspaces.now)
        }
        guard !rows.isEmpty else { return }
        if !timed("ws.metal.update", { list.update(rows: rows, animated: false) }) { show(animated: false) }
    }

    /// What VoiceOver reads of a row held `pending` (`WorkspacesMetalPresenter.pendingSpoken`): its words, hint,
    /// actions and identifier, made when VoiceOver asks and not kept (the row still converts for drawing when it comes
    /// near), so every row of the list is a VoiceOver element, drawn or not.
    func spokenContent(_ id: String) -> WorkspacesMetalContent? {
        guard case let .row(model)? = items[id] else { return nil }
        return WorkspacesMetalSnapshotBuilder.spokenContent(model, body: .pending(showsLine: false), spacing: 0,
                                                           now: SurfaceMinuteClock.workspaces.now)
    }
}
#endif
