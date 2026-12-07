public import CmuxNextCompat
public import CmuxNextDesign
public import Observation

/// Client-side view state for status symbols that belong to a workspace row.
/// The daemon keeps the report until its owner replaces or clears it. A row
/// symbol is still useful only until the person enters that workspace, so the
/// app remembers the report that was seen and filters that same report on every
/// sidebar layout, including a collapsed or narrow one.
///
/// A running agent turn (`working`) is never seen away: it is what the workspace does now, not
/// news about it, so the row's spinner shows exactly while a turn runs (cmux#66240). Its report
/// keeps one identity for the whole turn and every later one (`acp:<session>`, no update time),
/// so hiding it once it was seen hid the spinner of every turn that chat ran after (cmux#48270).
@MainActor @Observable
public final class SidebarStatusSeenStore {
    /// Not observed as a whole: a row reads its own workspace's ``revisions`` cell. Observed, a look at one
    /// workspace (`markSeen`) wrote this dictionary and woke every row that ever filtered its reports, so entering
    /// one workspace re-mapped all of them (1,451 in the stress session).
    @ObservationIgnored private var seen: [String: Set<StatusReport>] = [:]
    /// One revision per workspace keeps a look at one row from waking every row.
    private let revisions = ObservedMap<String, UInt64>()
    /// Where a look says whose sidebar row changed. The shared ``StatusMapping``'s store is made before the app is:
    /// the app sets this once (``StatusMapping/rows``).
    @ObservationIgnored public var rows: WorkspaceRowChanges

    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    #if DEBUG
    /// A store whose row changes nobody hears (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// Reports whose exact state has not been seen in `workspace`.
    public func visible(_ reports: [StatusReport], workspaceID: String?) -> [StatusReport] {
        guard let workspaceID else { return reports }
        _ = revisions[workspaceID]
        let seen = seen[workspaceID, default: []]
        guard !seen.isEmpty else { return reports }
        return reports.filter { !seen.contains($0) }
    }

    /// Marks the current row's reports as seen: every symbol is read on sight, as the blue dot
    /// is (Leo: "all these symbols, they need to be treated the same as the blue dot."). A changed
    /// report remains visible because its state, label, source, or update time changes its identity.
    /// The kept set is the current one, so reports that went away are forgotten. The one write of the seen
    /// reports: it names `workspaceID` when its row hides a report it showed.
    @discardableResult
    public func markSeen(_ reports: [StatusReport], workspaceID: String) -> Bool {
        let current = Set(reports.filter { $0.state.isVisible && !Self.isLive($0.state) })
        let old = seen[workspaceID, default: []]
        guard current != old else { return false }
        if current.isEmpty { seen[workspaceID] = nil } else { seen[workspaceID] = current }
        // Forgetting reports that went away hides nothing new: no row needs to redraw.
        guard !current.isSubset(of: old) else { return false }
        revisions[workspaceID] = (revisions[workspaceID] ?? 0) &+ 1
        rows.changed(workspaceID)
        return true
    }

    /// A state that says what runs now (an agent's turn), which a look never clears.
    nonisolated static func isLive(_ state: StatusIndicatorState) -> Bool { state.isWorking }
}
