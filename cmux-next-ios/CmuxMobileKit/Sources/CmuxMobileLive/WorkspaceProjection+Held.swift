import Foundation

/// The rows a phone holds, said to a Mac that cannot answer the phone's place in its changes
/// (`list-workspaces {have}`, `list-workspaces-have-v1`; cmux-tui `server/list_workspaces_have.rs`).
///
/// The Mac's daemon keeps the changes since a place in memory, and numbers every screen, pane,
/// split and tab again when it starts. So after it restarted, a phone that held 1,004 rows was
/// answered `since_stale` and read all of them again: 651 to 656 KB in 13 pages on a 1.5 Mbit/s
/// link (pair, 2026-12-14), though no row had changed but for those numbers.
///
/// Each row the Mac sends carries its digest (`h`, `list-workspaces-row-digest-v1`). The phone
/// sends the ids and digests of the rows it holds as the Mac sent them, and is answered the rows
/// that differ, the ids that are gone, and for a row that differs only in its slot numbers, the
/// numbers. The phone makes no digest: a row it changed itself (an event's patch) loses its `h`,
/// is not said, and comes whole.
extension WorkspaceProjection {
    /// The field of a row that carries its digest, and the digest's length: 12 characters of the
    /// row without its slot numbers, then 8 of the numbers (cmux-tui `tree_wire/row_digest.rs`).
    static let digestField = "h"
    static let digestCharacters = 20
    static let digestRowCharacters = 12

    /// The rows a `have` names: their ids and digests, in the same order.
    public struct Held: Sendable, Equatable {
        public var ids: [Int]
        public var digests: [String]

        /// The `have` object of a `list-workspaces` request.
        public var params: [String: Any] { ["ids": ids, "digests": digests.joined()] }
    }

    /// `row` after this phone changed it (an event's title, tab, pane or row): no longer the row
    /// the Mac's digest is of, so it carries none and no `have` names it.
    nonisolated static func edited(_ row: [String: Any]) -> [String: Any] {
        guard row[digestField] != nil else { return row }
        var row = row
        row.removeValue(forKey: digestField)
        return row
    }

    /// The rows held as the Mac sent them, for a `have`. Nil when there is no list, a row cannot
    /// be read, two rows share an id, or no row has a digest (a Mac that sends none): the list is
    /// read as pages.
    public func have() -> Held? {
        guard holdsList, let values = heldValues() else { return nil }
        var held = Held(ids: [], digests: [])
        var seen: Set<Int> = []
        for value in values {
            guard let id = value["id"] as? Int, seen.insert(id).inserted else { return nil }
            guard let digest = value[Self.digestField] as? String, digest.utf8.count == Self.digestCharacters,
                  digest.unicodeScalars.count == Self.digestCharacters else { continue }
            held.ids.append(id)
            held.digests.append(digest)
        }
        return held.ids.isEmpty ? nil : held
    }

    /// Merges `reply`, the Mac's answer to the `have` this projection gave as `asked`, into the
    /// rows held, without changing them (as ``caughtUp(with:from:always:)``; `whole` and `behind`
    /// go through `reset`, which takes the Mac's new place from the list).
    ///
    /// `stale`, and the list is read as pages, unless everything adds up: the reply answers a
    /// `have` (`held`), gives a place and the Mac's order, every row `asked` named is still held
    /// with that digest (an event that patched one while the reply was on its way took its
    /// digest), every held row the Mac lists was named or comes whole, and each renumbered row
    /// is a named one with exactly as many slot places as the Mac sent numbers.
    public func caughtUp(holding reply: Data, asked: Held) -> CaughtUp {
        guard holdsList, let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              object["ok"] as? Bool != false else { return .stale }
        let delta: [String: Any] = object["data"] as? [String: Any] ?? object
        guard delta["delta"] as? Bool == true, delta["held"] as? Bool == true, ListCursor(delta) != nil,
              delta["order"] is [Int], let changed = (delta["changed"] ?? [Any]()) as? [[String: Any]],
              let removed = (delta["removed"] ?? [Any]()) as? [Int],
              let renumbered = (delta["renumbered"] ?? [Any]()) as? [[Int]],
              var values = heldValues() else { return .stale }
        let ends: [UInt8] = Array((delta["renumbered_h"] as? String ?? "").utf8)
        let endCharacters: Int = Self.digestCharacters - Self.digestRowCharacters
        guard ends.count == renumbered.count * endCharacters else { return .stale }
        var places: [Int: Int] = [:]
        for (at, value) in values.enumerated() {
            if let id = value["id"] as? Int { places[id] = at }
        }
        var said: [Int: String] = [:]
        for (id, digest) in zip(asked.ids, asked.digests) { said[id] = digest }
        for (id, digest) in said {
            // A row said and no longer held (closed by an event) is not in the Mac's order either,
            // or the catch-up is `behind` and asked again.
            guard let at = places[id] else { continue }
            guard values[at][Self.digestField] as? String == digest else { return .stale }
        }
        // A row held that the Mac lists, was not told of (it has no digest here: this phone
        // changed it) and did not send: it would stay as this phone made it. The Mac sends every
        // row it was not told of, so this is a reply to another `have`.
        let sent: Set<Int> = Set(changed.compactMap { $0["id"] as? Int })
        for id in (delta["order"] as? [Int] ?? []) where places[id] != nil && said[id] == nil && !sent.contains(id) {
            return .stale
        }
        for (index, entry) in renumbered.enumerated() {
            guard let id = entry.first, let at = places[id], let digest = said[id],
                  var row = Self.renumbered(values[at], to: entry.dropFirst()) else { return .stale }
            let end = String(decoding: ends[index * endCharacters..<(index + 1) * endCharacters], as: UTF8.self)
            row[Self.digestField] = String(digest.prefix(Self.digestRowCharacters)) + end
            values[at] = row
        }
        return Self.mergedList(delta, into: values, under: heldEnvelope, changed: changed.count + removed.count + renumbered.count)
    }

    /// The Mac's whole list as a `list-workspaces` reply: `values` (the rows held) with `delta`'s
    /// changed rows replaced and its removed ones gone, under `envelope`. With the delta's `order`
    /// the list is those ids and no other, in that order; `behind` when it names a row not held.
    nonisolated static func mergedList(_ delta: [String: Any], into values: [[String: Any]], under envelope: [String: Any],
                                       changed: Int) -> CaughtUp {
        var fields = envelope
        fields["workspaces"] = values
        var behind = false
        WorkspaceSync.mergeDelta(delta, into: &fields, snapshotRevision: nil)
        if let order = delta["order"] as? [Int] {
            // In the Mac's order, and only the rows it names: `mergeDelta` puts the rest after them.
            let merged: [[String: Any]] = fields["workspaces"] as? [[String: Any]] ?? []
            let mergedIDs: Set<Int> = Set(merged.compactMap { $0["id"] as? Int })
            // The ids of the order this phone holds a row for, in the Mac's order.
            let named: [Int] = order.filter(mergedIDs.contains)
            let listed = Array(merged.prefix(named.count))
            guard listed.count == named.count, zip(listed, named).allSatisfy({ $0["id"] as? Int == $1 }) else { return .stale }
            fields["workspaces"] = listed
            behind = named.count < order.count
        }
        let whole: [String: Any] = ["ok": true, "data": fields]
        guard let bytes = try? JSONSerialization.data(withJSONObject: whole) else { return .stale }
        return behind ? .behind(bytes, changed: changed) : .whole(bytes, changed: changed)
    }

    /// `row` with its slot numbers set to `numbers`, or nil unless there is exactly one number for
    /// each slot place. The places and their order are the capability's (cmux-tui `visit_slots`):
    /// for each screen its `id`, `active_pane`, `zoomed_pane`, its `layout` (a leaf's `pane`; a
    /// split's `split`, then `a`, then `b`; a stack's `panes`, then `expanded`), each of its
    /// `columns` (`id`, `layout`, then each of its `rows`: `id`, `layout`), then each pane's `id`
    /// and each of its tabs' `surface`. A place with no whole number at it is skipped.
    ///
    /// Any place counted here that the Mac did not count (it skips a boolean or a fraction) leaves
    /// a number short: nil, never a number at another place.
    nonisolated static func renumbered(_ row: [String: Any], to numbers: ArraySlice<Int>) -> [String: Any]? {
        var slots = SlotNumbers(rest: numbers)
        var row = row
        slots.each(&row, "screens") { slots, screen in
            slots.set(&screen, "id")
            slots.set(&screen, "active_pane")
            slots.set(&screen, "zoomed_pane")
            slots.layout(&screen, "layout")
            slots.each(&screen, "columns") { slots, column in
                slots.set(&column, "id")
                slots.layout(&column, "layout")
                slots.each(&column, "rows") { slots, line in
                    slots.set(&line, "id")
                    slots.layout(&line, "layout")
                }
            }
            slots.each(&screen, "panes") { slots, pane in
                slots.set(&pane, "id")
                slots.each(&pane, "tabs") { slots, tab in slots.set(&tab, "surface") }
            }
        }
        return slots.short || !slots.rest.isEmpty ? nil : row
    }
}

/// The numbers still to place while a row's slots are set (`WorkspaceProjection.renumbered`).
private struct SlotNumbers {
    var rest: ArraySlice<Int>
    /// A slot place came after the last number.
    var short = false

    private mutating func next(for held: Any?) -> Int? {
        guard let held = held as? Int, held >= 0 else { return nil }
        guard let number = rest.popFirst() else {
            short = true
            return nil
        }
        return number
    }

    mutating func set(_ object: inout [String: Any], _ key: String) {
        if let number = next(for: object[key]) { object[key] = number }
    }

    mutating func layout(_ object: inout [String: Any], _ key: String) {
        guard var node = object[key] as? [String: Any] else { return }
        switch node["type"] as? String {
        case "leaf":
            set(&node, "pane")
        case "split":
            set(&node, "split")
            layout(&node, "a")
            layout(&node, "b")
        case "stack":
            if var panes = node["panes"] as? [Any] {
                for at in panes.indices {
                    if let number = next(for: panes[at]) { panes[at] = number }
                }
                node["panes"] = panes
            }
            set(&node, "expanded")
        default:
            return
        }
        object[key] = node
    }

    mutating func each(_ object: inout [String: Any], _ key: String, _ body: (inout SlotNumbers, inout [String: Any]) -> Void) {
        guard var items = object[key] as? [Any] else { return }
        for at in items.indices {
            guard var item = items[at] as? [String: Any] else { continue }
            body(&self, &item)
            items[at] = item
        }
        object[key] = items
    }
}
