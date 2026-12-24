import Foundation

extension StudioLayout {
    /// The returned record is also the undo operation's durable identity. A menu
    /// can stay open across close events, so its row number is never an identity.
    nonisolated mutating func close(_ ids: Set<String>, in key: String, window: String?,
                                   at time: UInt64) -> StudioClosed? {
        guard let index = works.firstIndex(where: { $0.key == key }) else { return nil }
        let original = works[index]
        var kept = original
        var removed = original
        var positions = [String: Int]()
        var focused = 0
        for (p, pane) in original.panes.enumerated() {
            if pane.id == original.focused { focused = p }
            for (t, tab) in pane.tabs.enumerated() where ids.contains(tab.id) { positions[tab.id] = t }
            removed.panes[p].tabs.removeAll { !ids.contains($0.id) }
            kept.panes[p].tabs.removeAll { ids.contains($0.id) }
            if ids.contains(pane.selection) {
                // Prefer the tab to the right even when we also closed tabs to the left.
                let old = pane.tabs.firstIndex { $0.id == pane.selection } ?? 0
                let following = pane.tabs.dropFirst(old).first { !ids.contains($0.id) }
                if let next = following ?? kept.panes[p].tabs.last { kept.panes[p].selection = next.id }
            }
        }
        guard !positions.isEmpty else { return nil }
        kept.panes.removeAll { $0.tabs.isEmpty }
        if kept.panes.isEmpty {
            works.remove(at: index)
        } else {
            if !kept.panes.contains(where: { $0.id == kept.focused }) {
                let next = original.panes.dropFirst(focused).first { pane in
                    pane.tabs.contains { !ids.contains($0.id) }
                }
                kept.focused = next?.id ?? kept.panes[kept.panes.count - 1].id
            }
            works[index] = kept
        }
        let record = StudioClosed(work: removed, position: index, tabs: Set(positions.keys), window: window,
                                  at: time, token: StudioKey.make(), tabPositions: positions)
        closed.append(record)
        return record
    }

    struct Restoration {
        let item: StudioWork
        let tab: String
        let pane: String
        let inserted: Bool
    }

    /// Undo is atomic. An invalid record never consumes another undo or
    /// overwrites the contents of a still-open workspace.
    nonisolated mutating func reopen(token: String, selecting requested: String? = nil) -> Restoration? {
        guard let index = closed.lastIndex(where: { $0.token == token }) else { return nil }
        let record = closed[index]
        let saved = record.work
        let current = works.firstIndex { $0.id == saved.id }
        var item = current.map { works[$0] } ?? saved
        if current == nil { item.panes.removeAll() }
        let source = saved.panes.first { pane in
            if let requested { return pane.tabs.contains { $0.id == requested } }
            return pane.id == saved.focused && !pane.tabs.isEmpty
        } ?? saved.panes.first { !$0.tabs.isEmpty }
        guard let source, let chosen = source.tabs.first(where: { $0.id == (requested ?? source.selection) }) ?? source.tabs.first else { return nil }
        for (p, archived) in saved.panes.enumerated() where !archived.tabs.isEmpty {
            let target: Int
            if let existing = item.panes.firstIndex(where: { $0.id == archived.id }) {
                target = existing
            } else {
                guard item.panes.count < 64 else { return nil }
                target = min(p, item.panes.count)
                var empty = archived
                empty.tabs = []
                empty.selection = archived.tabs.first { $0.id == archived.selection }?.id ?? archived.tabs[0].id
                item.panes.insert(empty, at: target)
            }
            for tab in archived.tabs {
                guard !item.panes.contains(where: { $0.tabs.contains { $0.id == tab.id } }) else { return nil }
                let count = item.panes[target].tabs.count
                let slot = record.tabPositions?[tab.id] ?? count
                item.panes[target].tabs.insert(tab, at: min(count, max(0, slot)))
            }
            if archived.id == source.id { item.panes[target].selection = chosen.id }
        }
        item.focused = source.id
        if let current { works[current] = item }
        else { works.insert(item, at: min(works.count, max(0, record.position))) }
        closed.remove(at: index)
        return Restoration(item: item, tab: chosen.key, pane: source.key, inserted: current == nil)
    }

    /// Receipts arrived after the first layout format. Assign old records a
    /// stable menu identity once when loading, before accepting new actions.
    nonisolated mutating func identifyClosedTabs() {
        for i in closed.indices where closed[i].token == nil { closed[i].token = StudioKey.make() }
    }
}
