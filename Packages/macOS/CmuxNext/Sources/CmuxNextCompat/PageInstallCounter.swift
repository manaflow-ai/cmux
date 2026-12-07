public import Observation

/// Bumped whenever a page is installed, so tab strips that show a live page
/// instead of its daemon record (incognito tabs) re-render once it exists.
/// `generation(of:)` moves when tab `key`'s page is installed or closed and
/// observes that tab only (a sidebar row: TYPING UNDER LOAD F6).
///
/// A sidebar row reads its tab's generation, so the counter itself names the tabs it moves
/// (``WorkspaceRowChanges/changed(tab:)``): ``bump(_:installed:)`` and ``forget(_:)`` are the only writes, and
/// no caller can move a generation without the report.
@MainActor @Observable
public final class PageInstallCounter {
    public private(set) var revision = 0
    @ObservationIgnored private let generations = ObservedMap<String, UInt64>()
    @ObservationIgnored private let rows: WorkspaceRowChanges

    public init(rows: WorkspaceRowChanges) { self.rows = rows }
    #if DEBUG
    /// A test's counter, with row changes nobody hears.
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// Tabs `keys` got a page (`installed`, which also moves `revision`) or lost one. Each bump moves the tab's
    /// generation, so each names its tab's rows; one report for the call.
    public func bump(_ keys: some Sequence<String>, installed: Bool = true) {
        if installed { revision &+= 1 }
        rows.batch { for key in keys { generations[key] = generation(of: key) &+ 1; rows.changed(tab: key) } }
    }

    /// Moves when tab `key`'s page is installed or closed; observes `key` only.
    public func generation(of key: String) -> UInt64 { generations[key] ?? 0 }

    /// Forgets a tab that is gone for good. The slot is cleared first so a
    /// reader of the tab's generation re-runs once, then the empty slot is
    /// dropped so a long session does not retain every closed tab id. A tab that never had a page says nothing.
    public func forget(_ key: String) {
        let had = generations.removeValue(forKey: key) != nil
        generations.removeSlot(forKey: key)
        if had { rows.changed(tab: key) }
    }
}
