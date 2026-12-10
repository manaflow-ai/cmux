import Foundation

// The fold-alone reading of one batch's upsert (`SidebarDocRecords.apply(batch:)`): a fold is view state, so a batch
// that only folds or opens groups redraws no row.

nonisolated extension SidebarDocRecords {
    /// The new fold when `new` changes only the fold of group `old`; nil for any other change.
    /// Only a change of the fold alone: an upsert that changes nothing the record shows may still
    /// move the item (its place lives in the reducer's order), so it redraws.
    ///
    /// Compares whole values, with no expression pattern on `old.body`: Swift 6.3.3 (Xcode 26.6)
    /// crashed in Release (CopyPropagation, "Found outside of lifetime use") on
    /// `case .group(name, color, icon, _) = old.body` with `old` borrowed from `items`.
    static func foldOnly(from old: SidebarDocItem, to new: SidebarDocItem) -> Bool? {
        guard let collapsed = new.body.groupCollapsed, let wasCollapsed = old.body.groupCollapsed,
              collapsed != wasCollapsed else { return nil }
        var refolded = old
        refolded.body = old.body.withGroupCollapsed(collapsed)
        return refolded == new ? collapsed : nil
    }
}

nonisolated extension SidebarDocBody {
    /// A group's fold; nil for any other item.
    var groupCollapsed: Bool? {
        if case let .group(_, _, _, collapsed) = self { collapsed } else { nil }
    }

    /// This body with its group fold set to `collapsed`; any other body unchanged.
    func withGroupCollapsed(_ collapsed: Bool) -> SidebarDocBody {
        guard case let .group(name, color, icon, _) = self else { return self }
        return .group(name: name, color: color, icon: icon, collapsed: collapsed)
    }
}
