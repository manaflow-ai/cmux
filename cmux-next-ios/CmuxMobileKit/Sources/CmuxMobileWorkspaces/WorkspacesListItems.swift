/// The list model's items by id (`WorkspacesListModel.items`), held in 64 tables picked by the id's last bytes, so a
/// copy that changes one item copies one table (about a 64th of the items) and 64 references, not every item.
///
/// A model is a value that the model's memo, SwiftUI's last view value and the list's controller all hold. A patch of
/// one row (a pin, a busy agent's title) wrote into a dictionary they shared, which copied the whole dictionary, and
/// the old one was freed on a later update: in the Metal list's model, which holds every page (5000 rows), the model
/// step of a pin cost 0.54 ms against the UIKit list's 0.10 (the list bench, 2026-12-22).
struct WorkspacesListItems: Equatable, Sequence, ExpressibleByDictionaryLiteral {
    typealias Element = (key: String, value: WorkspacesListItem)

    private var tables: [[String: WorkspacesListItem]]
    private(set) var count = 0

    private static var tableCount: Int { 64 }

    init() {
        tables = Array(repeating: [:], count: Self.tableCount)
    }

    init(dictionaryLiteral elements: (String, WorkspacesListItem)...) {
        self.init()
        for (key, value) in elements { self[key] = value }
    }

    /// The id's table: its last four bytes (an id's varying end: "ws.w4999", a UUID's hex) times the 64-bit golden
    /// ratio, top six bits. Cheaper than a second full hash of the id; 5000 ids of either kind put at most 85 and 106
    /// in a table (78 is an even share).
    private static func table(_ key: String) -> Int {
        var value: UInt64 = 0
        for byte in key.utf8.suffix(4) { value = value << 8 | UInt64(byte) }
        return Int((value &* 0x9E37_79B9_7F4A_7C15) >> 58)
    }

    var isEmpty: Bool { count == 0 }

    subscript(key: String) -> WorkspacesListItem? {
        get { tables[Self.table(key)][key] }
        set {
            if let newValue {
                updateValue(newValue, forKey: key)
            } else {
                removeValue(forKey: key)
            }
        }
    }

    /// As `Dictionary.updateValue(_:forKey:)`: the item `key` had, if any.
    @discardableResult
    mutating func updateValue(_ value: WorkspacesListItem, forKey key: String) -> WorkspacesListItem? {
        let old = tables[Self.table(key)].updateValue(value, forKey: key)
        if old == nil { count += 1 }
        return old
    }

    @discardableResult
    mutating func removeValue(forKey key: String) -> WorkspacesListItem? {
        let old = tables[Self.table(key)].removeValue(forKey: key)
        if old != nil { count -= 1 }
        return old
    }

    mutating func reserveCapacity(_ capacity: Int) {
        let each = capacity / Self.tableCount + 8
        for index in tables.indices { tables[index].reserveCapacity(each) }
    }

    var keys: LazyMapSequence<Self, String> { lazy.map(\.key) }

    func makeIterator() -> FlattenSequence<[[String: WorkspacesListItem]]>.Iterator {
        tables.joined().makeIterator()
    }

    var underestimatedCount: Int { count }

    /// The most items one table holds: what a copy that changes one item copies (tests).
    var largestTable: Int { tables.map(\.count).max() ?? 0 }
}

extension ListApplyPlan {
    /// The plan between two models' items (`make(old:oldItems:new:newItems:same:)` over `WorkspacesListItems`).
    static func make(old: [ListSectionIDs], oldItems: WorkspacesListItems, new: [ListSectionIDs],
                     newItems: WorkspacesListItems,
                     same: (WorkspacesListItem, WorkspacesListItem) -> Bool) -> ListApplyPlan {
        make(old: old, oldItem: { oldItems[$0] }, new: new, newItem: { newItems[$0] }, same: same)
    }
}
