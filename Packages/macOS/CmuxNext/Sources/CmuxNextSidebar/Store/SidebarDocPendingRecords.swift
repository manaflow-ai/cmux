import Foundation

/// What pending sidebar-document changes write on item records (#26382): a group's name, color or
/// icon (`group.update`), a new group (`group.create`, with its space) and an item's own fields (`item.update`: its
/// space, label, span, icon). The mirror's rows place every pending
/// change at once, but the rows draw names, colors and icons from the records, and the confirmed
/// records change only with the daemon's batch: a rename, a recolor or New Group showed only after
/// the echo. Each change's writes hold from its intent until its key settles (its batch applied, a
/// refusal, a no-op reply, or a load after the reply); `applied(to:)` lays them over the confirmed
/// records in order, at read time, so a confirmed change to another field still shows. Which writes an op makes and
/// how they lay over the records is the Rust `sidebar_pending_records` op (`SidebarDocPendingWire`); the keys are this store's.
nonisolated struct SidebarDocPendingRecords {
    private struct Entry {
        var key: String
        /// The writes of the change's ops, as the Rust op answered them (JSON).
        var writes: [Any]
        /// The daemon answered: only its batch (or a load) is still to come.
        var replied = false
    }

    private var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    /// Notes what `ops` (a `sidebar.apply` op array, as JSON) write on records, under `key`. False when they write none
    /// (a move, a pin, a fold: the mirror's rows show those, or the window's fold does).
    @discardableResult
    mutating func add(key: String, ops: Data, records: SidebarDocRecords) -> Bool {
        guard let ops = try? JSONSerialization.jsonObject(with: ops),
              let reply = SidebarDocPendingWire.call(["op": "writes", "ops": ops], items: records.items.values),
              let writes = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["writes"] as? [Any],
              !writes.isEmpty else { return false }
        entries.append(Entry(key: key, writes: writes))
        return true
    }

    /// Ends `key`'s writes; true when it had some.
    @discardableResult
    mutating func remove(_ key: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return false }
        entries.remove(at: index)
        return true
    }

    /// The daemon answered `key`: a load from here on has its writes.
    mutating func noteReplied(_ key: String) {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return }
        entries[index].replied = true
    }

    /// The keys the daemon has answered: a load asked for from here on holds their changes (or never will).
    var replied: Set<String> { Set(entries.filter(\.replied).map(\.key)) }

    /// `records` with every pending write applied, in order. Only the records the writes name go to Rust.
    func applied(to records: SidebarDocRecords) -> SidebarDocRecords {
        let writes = entries.flatMap(\.writes)
        let named = Set(writes.compactMap(SidebarDocPendingWire.id)).compactMap { records.items[$0] }
        guard let reply = SidebarDocPendingWire.call(["op": "apply", "writes": writes], items: named),
              let applied = try? JSONDecoder().decode(SidebarDocPendingWire.Applied.self, from: reply) else { return records }
        var records = records
        for (id, item) in applied.items { records.items[id] = SidebarDocPendingWire.record(item, over: records.items[id]) }
        return records
    }
}
