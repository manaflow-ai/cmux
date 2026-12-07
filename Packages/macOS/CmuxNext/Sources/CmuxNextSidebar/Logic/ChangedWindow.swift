import Foundation

/// The part of a list one change touched: `old` and `new` share their first `prefix` elements and, after those,
/// their last `suffix` ones. What is left between them is the window: one new element for an insert, one old element
/// for a remove, the elements between the two places for a move, nothing for a list that did not change.
///
/// A sidebar set hands the model every row again, as values. Finding the changed ones by value (a dictionary keyed by
/// each row, an `==` of each pair) hashed or compared every row's 50 fields and strings and copied each row to do it:
/// 40 stalls of up to 406 ms in a 1,484-workspace session. An element that is a copy of the old one holds the same
/// words (the same string and array storage), so it is found the same by those words alone: no field is read, no
/// reference is retained and no string is compared. Only an element whose words differ is compared by value, and the
/// scan stops at the first one that is not equal. The rules that read a change (`RustSidebarSections`, the row content
/// changes, the list's splice) then read the window, never the list.
nonisolated struct ChangedWindow: Equatable, Sendable {
    /// The leading elements `old` and `new` share.
    var prefix: Int
    /// The trailing elements they share after the prefix (never overlapping it in the shorter list).
    var suffix: Int

    /// The window's place in a list of `count` elements.
    func range(in count: Int) -> Range<Int> { prefix..<max(prefix, count - suffix) }

    /// Whether lists of `old` and `new` elements are the same list: nothing is left between prefix and suffix.
    func isEmpty(old: Int, new: Int) -> Bool { old == new && prefix + suffix == old }

    /// What finding a window read: elements found the same by their storage, and elements compared by value.
    struct Work: Equatable, Sendable {
        var scanned = 0
        var compared = 0
    }

    /// The window of the change from `old` to `new`.
    static func of<Element: Equatable>(_ old: [Element], _ new: [Element], work: inout Work) -> ChangedWindow {
        let limit = min(old.count, new.count)
        return old.withUnsafeBufferPointer { before in
            new.withUnsafeBufferPointer { after in
                guard limit > 0, let o = before.baseAddress, let n = after.baseAddress else { return ChangedWindow(prefix: 0, suffix: 0) }
                // One array, or a copy nothing wrote to: no element is read.
                if o == n, before.count == after.count { return ChangedWindow(prefix: limit, suffix: 0) }
                var prefix = 0
                while prefix < limit, same(o + prefix, n + prefix, &work) { prefix += 1 }
                var suffix = 0
                let room = limit - prefix
                while suffix < room, same(o + (before.count - 1 - suffix), n + (after.count - 1 - suffix), &work) { suffix += 1 }
                return ChangedWindow(prefix: prefix, suffix: suffix)
            }
        }
    }

    /// Whether `old[oldRange]` and `new[newRange]` are the same elements in the same order, read as `of` reads them.
    static func same<Element: Equatable>(_ old: [Element], _ oldRange: Range<Int>, _ new: [Element], _ newRange: Range<Int>,
                                         work: inout Work) -> Bool {
        guard oldRange.count == newRange.count, oldRange.clamped(to: old.indices) == oldRange,
              newRange.clamped(to: new.indices) == newRange else { return false }
        guard !oldRange.isEmpty else { return true }
        return old.withUnsafeBufferPointer { before in
            new.withUnsafeBufferPointer { after in
                guard let o = before.baseAddress, let n = after.baseAddress else { return false }
                if o == n, oldRange == newRange { return true }
                for i in 0..<oldRange.count where !same(o + oldRange.lowerBound + i, n + newRange.lowerBound + i, &work) { return false }
                return true
            }
        }
    }

    /// Whether `old` and `new` are one array's storage: a copy nothing wrote to.
    static func sharesStorage<Element>(_ old: [Element], _ new: [Element]) -> Bool {
        guard old.count == new.count else { return false }
        return old.withUnsafeBufferPointer { before in
            new.withUnsafeBufferPointer { after in before.baseAddress == after.baseAddress }
        }
    }

    /// Whether two elements are equal: the same words (a copy), or equal by value.
    private static func same<Element: Equatable>(_ old: UnsafePointer<Element>, _ new: UnsafePointer<Element>, _ work: inout Work) -> Bool {
        // crash-allow: both pointers come from `withUnsafeBufferPointer` over arrays that hold the element at that
        // index for the whole call, and `size` bytes of each are the element's own stored words; nothing is written.
        if memcmp(old, new, MemoryLayout<Element>.size) == 0 {
            work.scanned += 1
            return true
        }
        work.compared += 1
        return old.pointee == new.pointee
    }
}
