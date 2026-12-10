/// The part of a list one change touched: `old` and `new` share their first `prefix` elements and, after those,
/// their last `suffix` ones. What is left between them is the window: one new element for an insert, one old element
/// for a remove, the elements between the two places for a move, nothing for a list that did not change.
///
/// A sidebar set hands the model every row again, as values. Finding the changed ones by value (a dictionary keyed by
/// each row, an `==` of each pair) hashed or compared every row's 50 fields and strings and copied each row to do it:
/// 40 stalls of up to 406 ms in a 1,484-workspace session. A row that is a copy of the old one shares its storage
/// (`SidebarWorkspace.isSameCopy`), so it is known unchanged by one reference compare; only an element that is not a
/// copy is compared by value, and the scan stops at the first one that is not equal. The rules that read a change
/// (`RustSidebarSections`, the row content changes, the list's splice) then read the window, never the list.
nonisolated struct ChangedWindow: Equatable, Sendable {
    /// The leading elements `old` and `new` share.
    var prefix: Int
    /// The trailing elements they share after the prefix (never overlapping it in the shorter list).
    var suffix: Int

    /// The window's place in a list of `count` elements.
    func range(in count: Int) -> Range<Int> { prefix..<max(prefix, count - suffix) }

    /// Whether lists of `old` and `new` elements are the same list: nothing is left between prefix and suffix.
    func isEmpty(old: Int, new: Int) -> Bool { old == new && prefix + suffix == old }

    /// What finding a window read: elements known the same as copies, and elements compared by value.
    struct Work: Equatable, Sendable {
        var copies = 0
        var compared = 0
    }

    /// The window of the change from `old` to `new`. `copy`: whether two elements are copies of one value, known
    /// without reading it.
    static func of<Element: Equatable>(_ old: [Element], _ new: [Element], copy: (Element, Element) -> Bool,
                                       work: inout Work) -> ChangedWindow {
        let limit = min(old.count, new.count)
        var prefix = 0
        while prefix < limit, same(old[prefix], new[prefix], copy, &work) { prefix += 1 }
        var suffix = 0
        let room = limit - prefix
        while suffix < room, same(old[old.count - 1 - suffix], new[new.count - 1 - suffix], copy, &work) { suffix += 1 }
        return ChangedWindow(prefix: prefix, suffix: suffix)
    }

    /// Whether `old[oldRange]` and `new[newRange]` are the same elements in the same order, read as `of` reads them.
    static func same<Element: Equatable>(_ old: [Element], _ oldRange: Range<Int>, _ new: [Element], _ newRange: Range<Int>,
                                         copy: (Element, Element) -> Bool, work: inout Work) -> Bool {
        guard oldRange.count == newRange.count, oldRange.clamped(to: old.indices) == oldRange,
              newRange.clamped(to: new.indices) == newRange else { return false }
        for i in 0..<oldRange.count where !same(old[oldRange.lowerBound + i], new[newRange.lowerBound + i], copy, &work) { return false }
        return true
    }

    private static func same<Element: Equatable>(_ old: Element, _ new: Element, _ copy: (Element, Element) -> Bool, _ work: inout Work) -> Bool {
        if copy(old, new) {
            work.copies += 1
            return true
        }
        work.compared += 1
        return old == new
    }
}

nonisolated extension SidebarNode {
    /// Whether the two are copies of one workspace row (`SidebarWorkspace.isSameCopy`): known without reading the row.
    /// A group or an item is never known so; it is compared.
    func isSameCopy(as other: SidebarNode) -> Bool {
        if case let .workspace(mine) = self, case let .workspace(theirs) = other { mine.isSameCopy(as: theirs) } else { false }
    }
}

nonisolated extension ChangedWindow {
    /// The window of a section's nodes.
    static func of(_ old: [SidebarNode], _ new: [SidebarNode], work: inout Work) -> ChangedWindow {
        of(old, new, copy: { $0.isSameCopy(as: $1) }, work: &work)
    }

    /// Whether two runs of nodes are the same nodes in the same order.
    static func same(_ old: [SidebarNode], _ oldRange: Range<Int>, _ new: [SidebarNode], _ newRange: Range<Int>, work: inout Work) -> Bool {
        same(old, oldRange, new, newRange, copy: { $0.isSameCopy(as: $1) }, work: &work)
    }
}

nonisolated extension Array {
    /// Whether this and `other` are one array's storage: a copy nothing wrote to.
    func sharesStorage(with other: [Element]) -> Bool {
        guard count == other.count else { return false }
        // crash-allow: the two base addresses are compared, never read through.
        return withUnsafeBufferPointer { mine in other.withUnsafeBufferPointer { theirs in mine.baseAddress == theirs.baseAddress } }
    }
}
