import CmuxNextCompat
import Foundation

/// Whether the sidebar document as it draws places an item of a ref other than a workspace (the Chief), one observed
/// cell per ref someone reads (`SidebarDocStore.placesItem(with:)`). Every window's top-items feed reads it, so it
/// must not wake per document change: it read the store's `version` and asked the mirror for every row (one JSON
/// encode of every live workspace and one Rust call per window) for each workspace made, closed or moved.
///
/// Whether such an item draws depends on that item, the groups above it and its section, never on a workspace item:
/// a workspace is never a group or a section. So the cells are asked again (one mirror call for all of them) only
/// when a change may touch something that is not a workspace item: a load, an echoed batch that writes a section or a
/// non-workspace item, an intent whose ops name one, and the settling (echo, refusal, drop, load) of such an intent.
/// Which rows draw stays the reducer's (`rows`); this only decides when to ask it.
@MainActor
final class SidebarDocPlacements {
    private let cells = ObservedMap<LayoutItemRef, Bool>()
    /// The refs read so far: each answer covers these.
    private var watched: Set<LayoutItemRef> = []
    /// Intents not settled yet whose ops may change whether a watched item draws.
    private(set) var keys: Set<String> = []

    /// Whether `ref` draws; observes that ref's cell only. `ask` answers which watched refs draw now.
    func places(_ ref: LayoutItemRef, ask: (Set<LayoutItemRef>) -> Set<LayoutItemRef>) -> Bool {
        if watched.insert(ref).inserted { cells[ref] = ask([ref]).contains(ref) }
        return cells[ref] ?? false
    }

    /// Answers every watched ref again (one mirror call); an unchanged answer notifies nobody.
    func refresh(_ ask: (Set<LayoutItemRef>) -> Set<LayoutItemRef>) {
        guard !watched.isEmpty else { return }
        let drawn = ask(watched)
        for ref in watched { cells[ref] = drawn.contains(ref) }
    }

    /// An intent was applied to the mirror: answered again when its ops may move a watched item.
    func intent(_ key: String, ops: Data, records: SidebarDocRecords, ask: (Set<LayoutItemRef>) -> Set<LayoutItemRef>) {
        guard Self.mayPlace(ops: ops, records: records) else { return }
        keys.insert(key)
        refresh(ask)
    }

    /// Intents `settled` ended (echoed, refused, dropped, loaded): answered again when one of them was such an
    /// intent, or when `touched` (a batch or load that may move one).
    func settle(_ settled: some Sequence<String>, touched: Bool = false, ask: (Set<LayoutItemRef>) -> Set<LayoutItemRef>) {
        var hit = touched
        for key in settled where keys.remove(key) != nil { hit = true }
        if hit { refresh(ask) }
    }

    /// The document went away or came back: every pending intent is moot.
    func reset(_ ask: (Set<LayoutItemRef>) -> Set<LayoutItemRef>) {
        keys = []
        refresh(ask)
    }

    /// Whether intent `ops` may change whether a non-workspace item draws: false only when every op moves, pins,
    /// archives, adds or removes workspace items and nothing else. An op this does not know counts as may.
    nonisolated static func mayPlace(ops: Data, records: SidebarDocRecords) -> Bool {
        guard let list = try? JSONSerialization.jsonObject(with: ops) as? [[String: Any]] else { return true }
        return list.contains { op in
            guard let name = op["op"] as? String, workspaceOps.contains(name) else { return true }
            var ids = op["items"] as? [String] ?? []
            if let id = op["id"] as? String { ids.append(id) }
            if let item = op["item"] as? [String: Any] {
                let body = item["body"] as? [String: Any]
                guard body?["type"] as? String == "workspace" else { return true }
                if let id = item["id"] as? String, records.items[id].map({ $0.body.workspace == nil }) == true { return true }
                return false
            }
            return ids.isEmpty || ids.contains { records.items[$0]?.body.workspace == nil }
        }
    }

    private nonisolated static let workspaceOps: Set<String> = [
        "move", "pin", "unpin", "archive", "unarchive", "item.add", "item.put", "item.remove", "item.update",
    ]

    /// Whether batch `data` may change whether a non-workspace item draws: it writes a section, or an item that is
    /// (or was, in `records` before it applies) not a workspace. Undecodable counts as may.
    nonisolated static func mayPlace(batch data: Data, records: SidebarDocRecords) -> Bool {
        guard let batch = try? JSONDecoder().decode(SidebarDocWire.Batch.self, from: data) else { return true }
        return batch.changes.contains { lossy in
            guard let change = lossy.value else { return true }
            switch change.resource {
            case "sidebar_section": return true
            case "sidebar_item":
                if let old = records.items[change.id], old.body.workspace == nil { return true }
                if change.kind == "state_upsert" { return change.item?.record.body.workspace == nil }
                return records.items[change.id] == nil
            default: return false
            }
        }
    }
}

extension SidebarDocStore {
    /// Which of `refs` the document as it draws holds an item of (one mirror call). Not a workspace ref: whether
    /// such an item draws never depends on which workspaces are live, so no live workspace is sent.
    ///
    /// A view with no live workspace draws no workspace row, and the mirror builds the next drag's acceptance over
    /// its last view's rows. So this is a read aside (`SidebarMirror.rows(_:aside:)`): the drag's begin views the
    /// list's rows again first. It was a plain view, and it runs with every fold of a group, which rebuilds nothing:
    /// after a fold, a drag found no place beside any workspace row until a drop made the list project again
    /// (user, 2026-12-08: "many rodianry rows very often cant be reordered ... the gaps in between the rows
    /// arentopening up").
    func drawnRefs(_ refs: Set<LayoutItemRef>) -> Set<LayoutItemRef> {
        guard isActive, let rows = mirror.rows(SidebarViewRequest(live: []), aside: true) else { return [] }
        var drawn: Set<LayoutItemRef> = []
        for row in rows {
            guard let id = row.item,
                  let ref = records.items[id].map({ SidebarDocProjection.ref($0.body, id: id) }) ?? Self.pendingRef(id),
                  refs.contains(ref) else { continue }
            drawn.insert(ref)
        }
        return drawn
    }

    /// `applyReceived`, then the placements: answered again when the batch may move a non-workspace item, echoes an
    /// intent that may, or a Chief change waits (the mirror may drop it with the batch).
    func placingReceived(batch data: Data) {
        let touched = !pendingChief.isEmpty || SidebarDocPlacements.mayPlace(batch: data, records: records)
        let key = SidebarDocWire.Batch.key(of: data)
        applyReceived(batch: data)
        placements.settle(key.map { [$0] } ?? [], touched: touched, ask: drawnRefs)
    }
}
