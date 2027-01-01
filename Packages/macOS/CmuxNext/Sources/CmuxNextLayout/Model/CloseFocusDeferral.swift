/// Tracks stand-in close focus state so ``LayoutModel`` never fires entry side effects
/// (`enterAttention`, `revealOnCanvas`, `LayoutFloatingPane.raise`) for `pane_close::successor` or
/// `apply(screens:)`'s flat neighbor ahead of `FocusCoordinator`'s authoritative pick, and remembers
/// the focus generation when an optimistic close hid the focused pane so a refusal can restore it.
public struct CloseFocusDeferral {
    private var isDeferring = false
    private var expectingStandIn: PaneID?
    private var provisional: PaneID?
    private var closedGenerations: [PaneID: (transaction: LayoutTransactionID, generation: UInt64)] = [:]

    public init() {}

    /// Marks the start of a deferred `showPaneClose` section; pass the return value to ``endDefer(_:)``.
    public mutating func beginDefer() -> Bool {
        let outer = isDeferring
        isDeferring = true
        return outer
    }

    /// Ends a deferred `showPaneClose` section started by ``beginDefer()``.
    public mutating func endDefer(_ outer: Bool) {
        isDeferring = outer
        if !outer { expectingStandIn = nil }
    }

    /// Records the focus `generation` when an optimistic `close` hid the focused pane.
    public mutating func rememberClosed(_ close: PendingPaneClose, generation: UInt64) {
        closedGenerations[close.pane] = (close.transaction, generation)
    }

    /// Returns and clears the remembered focus `generation` for `close`, if it hid the focused pane.
    public mutating func takeClosed(_ close: PendingPaneClose) -> UInt64? {
        guard let entry = closedGenerations[close.pane], entry.transaction == close.transaction else { return nil }
        closedGenerations.removeValue(forKey: close.pane)
        return entry.generation
    }

    /// Rekeys a remembered focus generation when a handed-off hold is adopted under a replacement close.
    mutating func rekeyClosed(from oldTransaction: LayoutTransactionID, to replacement: PendingPaneClose) {
        guard let entry = closedGenerations[replacement.pane], entry.transaction == oldTransaction else { return }
        closedGenerations[replacement.pane] = (replacement.transaction, entry.generation)
    }

    mutating func prune(_ paneCloses: [PaneID: PaneCloseHold]) {
        guard !closedGenerations.isEmpty else { return }
        var stale: [PaneID] = []
        for (pane, entry) in closedGenerations where paneCloses[pane]?.transaction != entry.transaction {
            stale.append(pane)
        }
        for pane in stale { closedGenerations.removeValue(forKey: pane) }
    }

    mutating func noteOverlaid(focused: PaneID?, paneCloses: [PaneID: PaneCloseHold], screens: [LayoutScreen]) {
        prune(paneCloses)
        expectingStandIn = focused.flatMap { pane in
            paneCloses[pane] != nil && !screens.contains(where: { $0.contains(pane) }) ? pane : nil
        }
    }

    mutating func noteApplyFallback(_ fallback: PaneID?) {
        expectingStandIn = nil
        provisional = fallback
    }

    mutating func resetPending() {
        expectingStandIn = nil
        provisional = nil
    }

    /// Returns true when `focus(_:notify:source:)` is `showPaneClose`'s own stand-in write,
    /// recording `target` as provisional so side effects run once when `FocusCoordinator` picks.
    mutating func consumeStandIn(notify: Bool, focused: PaneID?, target: PaneID) -> Bool {
        let standIn = !notify && (isDeferring || (expectingStandIn != nil && expectingStandIn == focused))
        expectingStandIn = nil
        if standIn { provisional = target }
        return standIn
    }

    /// Clears any provisional stand-in and returns true when `pane` matched it.
    mutating func consumeProvisional(_ pane: PaneID) -> Bool {
        let matched = provisional == pane
        provisional = nil
        return matched
    }
}
