import Foundation

/// The list model's items by id (`WorkspacesListModel.items`), held in tables picked by the id's last bytes, so a
/// copy that changes one item copies one table and the tables' references, not every item.
///
/// A model is a value that the model's memo, SwiftUI's last view value and the list's controller all hold. A patch of
/// one row (a pin, a busy agent's title) wrote into a dictionary they shared, which copied the whole dictionary, and
/// the old one was freed on a later update: in the Metal list's model, which holds every page (5000 rows), the model
/// step of a pin cost 0.54 ms against the UIKit list's 0.10 (the list bench, 2026-12-22).
///
/// 64 tables were still a 64th of the items a table: a fold writes each row of its group and the group's header, and
/// n5000's groups have about 66 rows, so a fold copied about 41 tables, 3000 row models, each a whole `Workspace`: 41715
/// items copied over the list bench's 14 folds, `ws.model` 9.7 to 15.1 ms against the UIKit list's 2.5 to 4.4. A model
/// reserved for many items (the Metal list's whole list) takes a table for about 8 of them (1024 at n5000), so a fold
/// copied 304 items, and `ws.model` was 3.9 to 6.0 ms (60 Hz sim, one pass, 2026-12-25). Each table is shared by
/// reference until a copy writes it (`isKnownUniquelyReferenced`): a write copies its table alone, and counts what it
/// copied (DEBUG, `WorkspacesListItemsCopies`).
struct WorkspacesListItems: Equatable, Sequence, ExpressibleByDictionaryLiteral {
    typealias Element = (key: String, value: WorkspacesListItem)

    /// One table's items, shared by the copies that have not written it.
    fileprivate final class Table: @unchecked Sendable {
        var entries: [String: WorkspacesListItem]
        init(_ entries: [String: WorkspacesListItem] = [:]) { self.entries = entries }
    }

    /// Every unwritten table of a new value: never uniquely referenced, so the first write of a table copies it (no
    /// entries) into its own. A value of the UIKit list's few pages allocates only the tables it writes.
    private static let empty = Table()

    private var tables: [Table]
    /// The table bits' shift: 64 less the bits of the table count.
    private var shift: UInt64
    private(set) var count = 0

    /// The tables of a value made without a capacity (the UIKit list's model, tests).
    private static var defaultBits: Int { 6 }
    /// A table for about this many items of a reserved capacity, and no more tables than 2^`maxBits`.
    private static var itemsPerTable: Int { 8 }
    private static var maxBits: Int {
        #if DEBUG
        if benchTables64 { return defaultBits }
        #endif
        return 11
    }

    #if DEBUG
    /// The list bench's A/B (`--env CMUX_LIST_ITEMS_TABLES=64`): every value in 64 tables, as before 2026-12-25.
    private static let benchTables64 = ProcessInfo.processInfo.environment["CMUX_LIST_ITEMS_TABLES"] == "64"
    #endif

    init() {
        self.init(bits: Self.defaultBits)
    }

    private init(bits: Int) {
        tables = Array(repeating: Self.empty, count: 1 << bits)
        shift = UInt64(64 - bits)
    }

    init(dictionaryLiteral elements: (String, WorkspacesListItem)...) {
        self.init()
        for (key, value) in elements { self[key] = value }
    }

    /// The id's table: its last four bytes (an id's varying end: "ws.w4999", a UUID's hex) times the 64-bit golden
    /// ratio, top bits. Cheaper than a second full hash of the id; 5000 ids of either kind put at most 85 and 106
    /// in one of 64 tables (78 is an even share).
    private func table(_ key: String) -> Int {
        var value: UInt64 = 0
        for byte in key.utf8.suffix(4) { value = value << 8 | UInt64(byte) }
        return Int((value &* 0x9E37_79B9_7F4A_7C15) >> shift)
    }

    var isEmpty: Bool { count == 0 }

    subscript(key: String) -> WorkspacesListItem? {
        get { tables[table(key)].entries[key] }
        set {
            if let newValue {
                updateValue(newValue, forKey: key)
            } else {
                removeValue(forKey: key)
            }
        }
    }

    /// The table at `index`, this value's own: a table another value still holds is copied first.
    private mutating func writable(_ index: Int) -> Table {
        #if DEBUG
        let shared = tables.withUnsafeBufferPointer { $0.baseAddress }
        #endif
        if !isKnownUniquelyReferenced(&tables[index]) {
            let entries = tables[index].entries
            if entries.isEmpty {
                tables[index] = Table()
            } else {
                #if DEBUG
                WorkspacesListItemsCopies.note(entries: entries.count)
                #endif
                let copy = Table(entries)
                // Copied now, while the old table still holds them, not at the first write through `copy`.
                copy.entries.reserveCapacity(entries.count + 1)
                tables[index] = copy
            }
        }
        #if DEBUG
        // The write made this value's references its own (they were another value's too).
        if tables.withUnsafeBufferPointer({ $0.baseAddress }) != shared { WorkspacesListItemsCopies.note(references: tables.count) }
        #endif
        return tables[index]
    }

    /// As `Dictionary.updateValue(_:forKey:)`: the item `key` had, if any.
    @discardableResult
    mutating func updateValue(_ value: WorkspacesListItem, forKey key: String) -> WorkspacesListItem? {
        let old = writable(table(key)).entries.updateValue(value, forKey: key)
        if old == nil { count += 1 }
        return old
    }

    @discardableResult
    mutating func removeValue(forKey key: String) -> WorkspacesListItem? {
        let index = table(key)
        guard tables[index].entries[key] != nil else { return nil }
        let old = writable(index).entries.removeValue(forKey: key)
        if old != nil { count -= 1 }
        return old
    }

    /// Room for `capacity` items. An empty value of many items takes a table for about `itemsPerTable` of them (the
    /// Metal list's whole model), so a later write copies a few items.
    mutating func reserveCapacity(_ capacity: Int) {
        if isEmpty {
            var bits = Self.defaultBits
            while bits < Self.maxBits, (1 << bits) * Self.itemsPerTable < capacity { bits += 1 }
            if bits != Self.defaultBits || tables.count != 1 << bits { self = Self(bits: bits) }
        }
        // As many buckets in all as 64 tables of the same items take: a small table's room for a few more, not 8.
        let each = capacity / tables.count + (tables.count > 1 << Self.defaultBits ? 1 : 8)
        for index in tables.indices { writable(index).entries.reserveCapacity(each) }
    }

    var keys: LazyMapSequence<Self, String> { lazy.map(\.key) }

    struct Iterator: IteratorProtocol {
        fileprivate let tables: [Table]
        fileprivate var index = 0
        fileprivate var inner: Dictionary<String, WorkspacesListItem>.Iterator?

        mutating func next() -> (key: String, value: WorkspacesListItem)? {
            while true {
                if let element = inner?.next() { return element }
                guard index < tables.count else { return nil }
                inner = tables[index].entries.makeIterator()
                index += 1
            }
        }
    }

    func makeIterator() -> Iterator {
        Iterator(tables: tables)
    }

    var underestimatedCount: Int { count }

    /// The same items. Tables two values still share are equal without a look at their items.
    static func == (a: Self, b: Self) -> Bool {
        guard a.count == b.count else { return false }
        if a.tables.count == b.tables.count {
            for (x, y) in zip(a.tables, b.tables) where x !== y {
                guard x.entries == y.entries else { return false }
            }
            return true
        }
        for (key, item) in a {
            guard b[key] == item else { return false }
        }
        return true
    }

    /// The most items one table holds: what a copy that changes one item copies (tests).
    var largestTable: Int { tables.map(\.entries.count).max() ?? 0 }

    /// How many tables the items are held in (tests).
    var tableCount: Int { tables.count }
}

#if DEBUG
/// What writes into shared items copied (`WorkspacesListItems.writable`): the items of the tables copied, and the
/// table references made a value's own. Tests read it around a patch: a fold or a splice copies a few tables, never
/// the whole list's items. The list bench reads it as `ws.model.itemsCopied` (`ListApplyProbe`).
enum WorkspacesListItemsCopies {
    nonisolated(unsafe) private(set) static var entries = 0
    nonisolated(unsafe) private(set) static var tables = 0
    nonisolated(unsafe) private(set) static var references = 0

    static func note(entries count: Int) {
        entries += count
        tables += 1
    }

    static func note(references count: Int) {
        references += count
    }

    static func reset() {
        entries = 0
        tables = 0
        references = 0
    }
}
#endif

extension ListApplyPlan {
    /// The plan between two models' items (`make(old:oldItems:new:newItems:same:)` over `WorkspacesListItems`).
    static func make(old: [ListSectionIDs], oldItems: WorkspacesListItems, new: [ListSectionIDs],
                     newItems: WorkspacesListItems,
                     same: (WorkspacesListItem, WorkspacesListItem) -> Bool) -> ListApplyPlan {
        make(old: old, oldItem: { oldItems[$0] }, new: new, newItem: { newItems[$0] }, same: same)
    }
}
