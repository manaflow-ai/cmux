public import CmuxNextDaemon
public import CmuxNextSettings

/// Where a new tab the user opens goes when not at the end (the end is nil: the daemon appends); `NewTabSlot` moves the
/// tab there once its pane lists it (cx-d0d.58).
public enum NewTabTarget: Equatable {
    /// Right after this tab, after its tab group; `joins`: in its group (a duplicate, as Chrome's).
    case after(TabModel, joins: Bool = false)
    /// First after the pinned tabs of the pane this tab is in.
    case start(TabModel)

    public var joins: TabModel? { if case .after(let tab, true) = self { tab } else { nil } } // whose group the new tab joins
    /// The tab that names the pane.
    public var anchor: TabModel { switch self { case .after(let tab, _), .start(let tab): tab } }

    public static func == (lhs: NewTabTarget, rhs: NewTabTarget) -> Bool {
        switch (lhs, rhs) { case (.after(let a, let x), .after(let b, let y)): return a === b && x == y; case (.start(let a), .start(let b)): return a === b; default: return false }
    }

    /// Where a new tab goes, nil for the end. `explicit` (the position actions, New Tab to the Right) wins for anyone;
    /// otherwise a person's Cmd-T or + follows `setting` (unset is ``NewTabPosition/fallback``) and a script's `tab new`
    /// appends. `current` is the selected or named tab, `pane` the pane's tabs (for the start with no current tab).
    public static func target(current: TabModel?, pane: [TabModel], explicit: NewTabPosition?, user: Bool, setting: NewTabPosition?) -> NewTabTarget? {
        switch explicit ?? (user ? setting ?? NewTabPosition.fallback : .end) {
        case .end: nil
        case .afterCurrent: current.map { .after($0) }
        case .start: (current ?? pane.first).map(NewTabTarget.start)
        }
    }
}
