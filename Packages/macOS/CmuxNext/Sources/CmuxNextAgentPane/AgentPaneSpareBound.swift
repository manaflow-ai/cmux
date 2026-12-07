import CmuxNextDesignTokens

/// How many prewarmed pages the New Tab spare pool (CmuxNextApp's `NewTabSparePool`) keeps parked: the pool's memory
/// bound.
///
/// One page was the pool's whole stock, and its replacement is made only after the open that took it drew
/// (``AgentPaneSpareRefiller``), then has to load, answer its handshake, draw and connect to acpmux before a chat may
/// take it (``AgentPaneSpareReadiness``). Every open inside that time found the pool empty or its page still
/// connecting and built its own page cold, and that cold page's load held the next replacement back again (the
/// refill never runs while a chat on screen has not drawn), so opens that came a second apart missed the pool again
/// and again: the app's own count on a 30-workspace bench run was 5 adopted, 15 empty, 27 not ready (2026-12-07).
///
/// The bound, at most ``pages`` parked pages at any time:
/// - none under memory pressure (the pool drops its pages and makes none until the level is normal again);
/// - one until the pool served its first open of this run (a launch loads one page) and in Low Power Mode, where a
///   chat's open takes no spare at all (``AgentPaneSpareReadiness``) so a second page would serve only a second Cmd-T;
/// - else ``capacity``, at most ``most``: two, the one an open takes and the one that serves the next open while the
///   first one's replacement loads. A third would only serve a third open inside one replacement's load.
///
/// Each parked page is one agent page (its web view and its connection to acpmux), the same page a tab holds once it
/// adopts it: the pool adds at most one page over what it kept before, and none to a tab's own cost.
public nonisolated struct AgentPaneSpareBound: Sendable, Equatable {
    /// The pool's stock once it is in use: the page an open takes, and one more for the open after it.
    public static let most = 2

    /// The pool served an open in this run (before that a launch keeps one page).
    public var used: Bool
    public var lowPower: Bool
    /// The pool's own capacity (``AgentPaneSpareSlot/capacity``; onboarding and tests set another).
    public var capacity: Int

    public init(used: Bool, lowPower: Bool, capacity: Int = AgentPaneSpareBound.most) {
        (self.used, self.lowPower, self.capacity) = (used, lowPower, capacity)
    }

    /// The bound with this Mac's Low Power Mode read now.
    @MainActor
    public static func now(used: Bool, capacity: Int) -> AgentPaneSpareBound {
        AgentPaneSpareBound(used: used, lowPower: LowPowerMode.system.isEnabled, capacity: capacity)
    }

    /// How many pages the pool keeps parked now.
    public var pages: Int {
        guard used else { return 1 }
        // A capacity over `most` is a caller's own (onboarding's prewarm): Low Power Mode leaves it as it was.
        return lowPower && capacity <= Self.most ? 1 : max(1, capacity)
    }
}
