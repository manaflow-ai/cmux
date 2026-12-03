import SwiftUI

public extension EnvironmentValues {
    /// Whether the row being drawn is the list's first row, top to bottom across its sections
    /// (docs/paged-list.md, "The first row"). A row reads it to draw what only the first row has:
    /// a plain list's separator above its first row, drawn inside the row so the rows start at the
    /// list's top.
    ///
    /// The list draws a row again when it becomes the first or stops being it (a row inserted
    /// above it, the first row removed), so the value is never stale.
    @Entry var pagedListRowIsFirst = false
}

/// Which rows the list draws again when its first row changes.
enum PagedListFirstRow {
    /// The row that was the first and the row that is now, when they differ: each draws itself
    /// with a new ``SwiftUICore/EnvironmentValues/pagedListRowIsFirst``. None when the first row
    /// stayed the first.
    static func redrawn<ID: Hashable>(oldFirst: ID?, newFirst: ID?) -> [ID] {
        guard oldFirst != newFirst else { return [] }
        return [oldFirst, newFirst].compactMap { $0 }
    }
}
