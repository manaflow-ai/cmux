/// Per-page event history used by browser freeze, discard and wake planning. The App supplies
/// the clock and page events; this state has no dependency on browser views or engines.
package struct BrowserHibernationHistory {
    package init() {}
    /// When each hidden page was last visible.
    package var hiddenAt: [String: ContinuousClock.Instant] = [:]
    /// When an agent last called each page (`noteAgentUse`).
    package var agentUsedAt: [String: ContinuousClock.Instant] = [:]
    /// When a page the probe kept awake (playing audio) is asked again.
    package var freezeKeptAt: [String: ContinuousClock.Instant] = [:]
    /// When the pointer last rested on each hidden tab: its strip cell, or a sidebar row of its workspace
    /// (`noteHover`, `noteWorkspaceHover`; plans/cmux-next/hover-preload-DESIGN.md).
    package var hoveredAt: [String: ContinuousClock.Instant] = [:]
    /// When the probe last kept each page; under pressure such a page ranks after the others
    /// for `keptBackoff` seconds, so one playing page does not hold up the relief of the rest.
    package var probeKeptAt: [String: ContinuousClock.Instant] = [:]
    /// When the person showed each tab lately (the ranking's `recentFocusCount`).
    package var focusHistory = FocusHistory()
    /// What each hidden page's probes said lately: the benefit of the doubt while it does not
    /// answer (the freeze probes, `freezeSeconds` apart, count the misses).
    package var probeHistory = PageProbeHistory()
    /// Clears expired hover intent as part of reading the remaining wake grace.
    package mutating func hoverLeft(_ key: String, now: ContinuousClock.Instant, grace: Double, canWake: Bool) -> Double? {
        guard let at = hoveredAt[key] else { return nil }
        let left = grace - (now - at).seconds
        if left > 0, canWake { return left }
        hoveredAt[key] = nil
        return nil
    }

    /// A kept page ranks behind others only until its backoff expires.
    package mutating func recentlyKept(_ key: String, now: ContinuousClock.Instant, backoff: Double) -> Bool {
        guard let kept = probeKeptAt[key] else { return false }
        if (now - kept).seconds < backoff { return true }
        probeKeptAt[key] = nil
        return false
    }

}
