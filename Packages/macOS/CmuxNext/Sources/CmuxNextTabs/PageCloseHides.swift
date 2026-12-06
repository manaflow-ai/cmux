import CmuxNextWakeups

/// Browser tabs a person closed whose page still decides its close (a live Chromium page runs its beforeunload first,
/// `BrowserUserClosing`): the tab leaves its strip in the close's own turn and its neighbour shows, while the page
/// decides in the background, its view and page kept (the app hides it with `HiddenTabClose`).
///
/// Leo 2026-12-04: "closing tabs is really slow for some reason. it's like... waiting for a tab to load then closing
/// instead of just closing it?" Before, the tab stayed in its strip until Chromium closed the page, which waits for
/// the page's renderer to run beforeunload: a GitHub page still loading (the neighbour a close just showed) held every
/// Cmd-W behind its load.
///
/// The page's own close (no handler, or Leave) lifts the hide in the turn its close takes the tab out again (no flash,
/// ``lift(_:)``). A page that asks ("Leave site?") brings its tab back at its place, selected, with the same page
/// (``restore(_:)``): the question is the person's. A page silent past ``limit`` (a hung renderer) closes without
/// asking (`Hide.close`), as Chrome's beforeunload timeout does.
///
/// ```swift
/// let hides = PageCloseHides()
/// hides.add("tab", .init(lift: { lifted = true }, restore: { restored = true }, close: { closed = true }))
/// hides.lift(["tab"]) // lifted; a later restore or the limit does nothing
/// ```
@MainActor
public final class PageCloseHides {
    /// What a hidden tab's hide can do.
    public struct Hide {
        /// The hide ends; the caller's close takes the tab out again in this same turn.
        public var lift: @MainActor () -> Void
        /// The tab comes back at its place, selected as it was.
        public var restore: @MainActor () -> Void
        /// The page stayed silent past the limit: close the tab without asking (its close lifts the hide).
        public var close: @MainActor () -> Void

        public init(lift: @escaping @MainActor () -> Void, restore: @escaping @MainActor () -> Void, close: @escaping @MainActor () -> Void) {
            self.lift = lift
            self.restore = restore
            self.close = close
        }
    }

    private var entries: [String: (hide: Hide, timer: DemandTimer)] = [:]
    private let clock: any Clock<Duration>
    /// The longest a hidden page may stay silent before its tab closes without asking.
    public var limit: Duration = .seconds(5)

    /// No tab hidden. `clock`: the limit's clock (tests pass their own).
    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    /// Whether tab `id` is hidden while its page decides.
    public func contains(_ id: String) -> Bool { entries[id] != nil }

    /// Hides tabs `ids` whose pages decide their close, each by `make` (nil: it stays), unless the pane they leave would
    /// keep no tab (`keepsATab` false): that pane's own close waits for its page.
    public func hide(_ ids: [String], keepsATab: Bool, by make: (String) -> Hide?) {
        guard keepsATab else { return }
        for id in ids where entries[id] == nil { if let hide = make(id) { add(id, hide) } }
    }

    /// The page asked to close its tab (`close`) or to come forward for its question: a hidden tab's hide lifts as its
    /// close takes it out in this turn, or the tab comes back.
    public func pageRequested(_ id: String, close: Bool) {
        if close { lift([id]) } else { restore(id) }
    }

    /// Tab `id` was hidden by `hide` while its page decides.
    public func add(_ id: String, _ hide: Hide) {
        take(id)?.restore()
        let timer = DemandTimer(owner: "tabs.pageCloseHide", clock: clock)
        timer.schedule(after: limit) { @MainActor [weak self] in self?.take(id)?.close() }
        entries[id] = (hide, timer)
    }

    /// Ends the hide of `ids` for a close that takes them out again in this same turn.
    public func lift(_ ids: [String]) {
        for id in ids { take(id)?.lift() }
    }

    /// The page asks its question: its tab comes back. False when it was not hidden.
    @discardableResult
    public func restore(_ id: String) -> Bool {
        guard let hide = take(id) else { return false }
        hide.restore()
        return true
    }

    private func take(_ id: String) -> Hide? {
        guard let entry = entries.removeValue(forKey: id) else { return nil }
        entry.timer.cancel()
        return entry.hide
    }

    nonisolated deinit {}
}
