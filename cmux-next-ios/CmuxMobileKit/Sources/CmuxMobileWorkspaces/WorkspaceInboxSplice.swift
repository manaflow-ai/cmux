import CmuxMobileModel
import Foundation

extension WorkspaceInbox {
    /// The update a whole build of `new` made over `old` when the store only spliced rows in and out (`RowSplice`):
    /// the rows to model again (those that came or changed, the Move Up / Down run ends that changed, every pinned row
    /// when the pinned rows changed) and the rows that came and went, for the Metal list's model to splice
    /// (`WorkspacesListSplicePatch`). Nil when anything else the model reads besides those rows differs: the Mac's
    /// order, the Macs' names on the rows, the loading state, the offline Macs' folds, a list that empties or fills,
    /// a Move Up / Down run that gains or loses its second row (every row of it changes).
    static func splicePatch(from old: WorkspaceInbox, to new: WorkspaceInbox, splice: RowSplice) -> Memo.Patch? {
        guard old.isMacOrder == new.isMacOrder, old.showsMacNames == new.showsMacNames, old.isLoading == new.isLoading,
              old.asleepNote == nil, new.asleepNote == nil,
              old.needsYou.isEmpty == new.needsYou.isEmpty, old.pinned.isEmpty == new.pinned.isEmpty,
              !old.recent.isEmpty, !new.recent.isEmpty, old.folds == new.folds else { return nil }
        let came = splice.inserted.union(splice.changed)
        let touched = came.union(splice.removed)
        // A row's dimming is its own: one of another row changes nothing but that row.
        guard old.stale.symmetricDifference(new.stale).isSubset(of: touched) else { return nil }
        var ends: Set<String> = []
        if old.moveRuns != new.moveRuns {
            for key in Set(old.moveRuns.keys).union(new.moveRuns.keys) where old.moveRuns[key] != new.moveRuns[key] {
                let (a, b) = (old.moveRuns[key], new.moveRuns[key])
                guard ((a?.count ?? 0) > 1) == ((b?.count ?? 0) > 1) else { return nil }
                for run in [a, b] {
                    if let run { ends.formUnion([run.firstID, run.lastID]) }
                }
            }
        }
        var rows = came
        // A pinned row's Move Up / Down reads every pinned row.
        if old.pinned.map(\.id) != new.pinned.map(\.id) { rows.formUnion(new.pinned.map(\.id)) }
        return Memo.Patch(rows: rows, moved: false, runEnds: ends.subtracting(splice.removed),
                          inserted: splice.inserted, removed: splice.removed, spliced: true)
    }
}
