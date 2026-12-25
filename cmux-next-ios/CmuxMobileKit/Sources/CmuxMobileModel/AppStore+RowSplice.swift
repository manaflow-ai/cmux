import Foundation

/// One change of `AppStore.workspaces` that only inserted and removed a few rows (a Mac's tree with a workspace more
/// or less), every other row kept as it was and where it was among the others, but for a few changed in place: the
/// revision it made and the rows' ids. A reader that holds the whole list (the Metal Workspaces list's model) splices
/// those rows in and out instead of building every row again.
public struct RowSplice: Equatable, Sendable {
    public var revision: Int
    public var inserted: Set<String>
    public var removed: Set<String>
    public var changed: Set<String>

    /// Rows a splice may insert, remove or change: a change of more is a new list.
    public static let limit = 32

    public init(revision: Int, inserted: Set<String>, removed: Set<String>, changed: Set<String>) {
        self.revision = revision
        self.inserted = inserted
        self.removed = removed
        self.changed = changed
    }

    /// The rows `new` inserted and removed from `old`, and those it changed in place, when every other row of `old`
    /// is in `new` unchanged and in the same order among the others; nil otherwise (a row moved, an id twice, more
    /// than `limit` rows). One pass over both lists: a row that differs is looked for a few rows ahead.
    static func between(_ old: [Workspace], _ new: [Workspace], revision: Int) -> RowSplice? {
        // Every row of the list is compared: `==` of two rows read from the arrays copied both first (every string,
        // array and box of each retained, then released), the most of `RowSplice.between` in a sample of the list
        // bench's insert-remove at n5000 (2026-12-25). Rows that are the same bytes (the rows a Mac's tree kept, copies
        // of the ones the store holds) are equal without that: only the others are compared.
        old.withUnsafeBufferPointer { old in
            new.withUnsafeBufferPointer { new in between(old, new, revision: revision) }
        }
    }

    /// Whether two rows are the same bytes: every string, array and box the same storage, every value the same, so
    /// equal (`==` compares them field by field). Rows that are not the same bytes (a field changed, or only padding
    /// between fields differs) are compared with `==`.
    @inline(__always)
    static func sameBytes(_ a: UnsafePointer<Workspace>, _ b: UnsafePointer<Workspace>) -> Bool {
        memcmp(a, b, MemoryLayout<Workspace>.size) == 0
    }

    private static func between(_ old: UnsafeBufferPointer<Workspace>, _ new: UnsafeBufferPointer<Workspace>,
                                revision: Int) -> RowSplice? {
        var splice = RowSplice(revision: revision, inserted: [], removed: [], changed: [])
        var i = old.startIndex
        var j = new.startIndex
        let ahead = limit
        while i < old.endIndex || j < new.endIndex {
            if i < old.endIndex, j < new.endIndex, old[i].id == new[j].id {
                if !sameBytes(old.baseAddress! + i, new.baseAddress! + j), old[i] != new[j] { splice.changed.insert(old[i].id) }
                i += 1
                j += 1
            } else if i == old.endIndex {
                splice.inserted.insert(new[j].id)
                j += 1
            } else if j == new.endIndex {
                splice.removed.insert(old[i].id)
                i += 1
            } else if let d = (1...ahead).first(where: { j + $0 < new.endIndex && new[j + $0].id == old[i].id }) {
                // `new[j..<j+d]` came in before `old[i]`.
                for k in j..<(j + d) { splice.inserted.insert(new[k].id) }
                j += d
            } else if let d = (1...ahead).first(where: { i + $0 < old.endIndex && old[i + $0].id == new[j].id }) {
                // `old[i..<i+d]` went.
                for k in i..<(i + d) { splice.removed.insert(old[k].id) }
                i += d
            } else {
                return nil
            }
            if splice.inserted.count + splice.removed.count + splice.changed.count > limit { return nil }
        }
        // A row in both went from one place to another: a move, not a splice.
        guard splice.inserted.isDisjoint(with: splice.removed), !splice.inserted.isEmpty || !splice.removed.isEmpty
        else { return nil }
        return splice
    }
}

extension AppStore {
    /// The rows the last change of `workspaces` spliced in and out (`RowSplice`), when the reader last saw
    /// `revision` and that change is the only one since; nil otherwise. Noted only while `notesRowSplices`.
    public func rowSplice(since revision: Int) -> RowSplice? {
        guard let lastRowSplice, lastRowSplice.revision == workspacesRevision, revision &+ 1 == workspacesRevision
        else { return nil }
        return lastRowSplice
    }
}
