import Foundation

/// Which agent drives which app browser tab through `browser.page.right`,
/// so two agents never drive one tab (plans/cmux-next/chief-browser-use-DESIGN.md).
///
/// A lease names its agent and lapses `ttl` after the agent last resolved
/// the tab, so an agent that stopped without `release` frees it. Each agent
/// also remembers the tabs it opened, which it gets back first: one per
/// workspace, since agents of one name (the CLI's default "Claude" or "Codex")
/// each work in their own workspace (https://github.com/manaflow-ai/cmux/issues/74419).
actor BrowserTabLeases {
    private struct Lease {
        var agent: String
        var expires: ContinuousClock.Instant
    }

    private var leases: [String: Lease] = [:]
    /// The tabs each agent opened, oldest first (the callers pick the one in their own place).
    private var opened: [String: [String]] = [:]
    /// The most tabs remembered per agent name; the oldest is forgotten first.
    private static let openedLimit = 64
    /// The tab each agent's work shows in Home's right column (one per agent).
    private var homeMirrors: [String: String] = [:]
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    /// - Parameters:
    ///   - ttl: how long a lease outlives the agent's last use (default 5 minutes:
    ///     longer than one Chief turn's pauses, short enough that a stopped Chief frees the tab).
    ///   - now: the clock; tests pass a fixed one.
    init(ttl: Duration = .seconds(300), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.ttl = ttl
        self.now = now
    }

    /// The tab `agent` opened that is one of `tabs` (its newest there).
    func openedTab(of agent: String, among tabs: Set<String>) -> String? {
        opened[agent]?.last(where: tabs.contains)
    }

    /// The tab of `tabs` that is `agent`'s own: the one it opened, else one it holds a live lease on.
    /// A new tab of the agent's opens right after it.
    func ownTab(of agent: String, among tabs: [String]) -> String? {
        if let agentOpened = opened[agent], !agentOpened.isEmpty {
            let tabSet = Set(tabs)
            if let tab = agentOpened.last(where: tabSet.contains) { return tab }
        }
        return heldTab(of: agent, among: tabs)
    }

    /// A tab of `tabs` on which `agent` holds a live lease (the first in `tabs` order).
    func heldTab(of agent: String, among tabs: [String]) -> String? {
        let instant = now()
        return tabs.first { leases[$0].map { $0.agent == agent && $0.expires > instant } ?? false }
    }

    /// Gives `tab` to `agent` (renewing its lease) unless another agent's
    /// lease on it has not lapsed; returns that agent then, nil once claimed.
    /// `opened` records the tab as the agent's own. One step, so two agents
    /// asking at once never both get the tab.
    /// `lasting` replaces `ttl` for this claim (a direct verb's shorter lease);
    /// a renewal never shortens a lease the agent already holds.
    func acquire(_ tab: String, for agent: String, opened isOwn: Bool = false, lasting: Duration? = nil) -> String? {
        let instant = now()
        if let lease = leases[tab], lease.agent != agent, lease.expires > instant { return lease.agent }
        var expires = instant + (lasting ?? ttl)
        if let lease = leases[tab], lease.agent == agent, lease.expires > expires { expires = lease.expires }
        leases[tab] = Lease(agent: agent, expires: expires)
        if isOwn {
            var own = opened[agent, default: []]
            if own.last != tab {
                if let index = own.firstIndex(of: tab) { own.remove(at: index) }
                own.append(tab)
                if own.count > Self.openedLimit { own.removeFirst(own.count - Self.openedLimit) }
                opened[agent] = own
            }
        }
        return nil
    }

    /// The agent whose lease on `tab` has not lapsed, if any.
    func holder(of tab: String) -> String? {
        guard let lease = leases[tab], lease.expires > now() else { return nil }
        return lease.agent
    }

    /// Records `tab` as `agent`'s Home mirror (``BrowserPageService/mirrorIntoHome(_:for:call:mirrors:leases:)``);
    /// returns the tab it mirrored before, if any.
    func noteHomeMirror(_ tab: String, for agent: String) -> String? {
        defer { homeMirrors[agent] = tab }
        return homeMirrors[agent]
    }

    /// Drops the leases `agent` holds and forgets the tabs it opened, only among `scope` when given (the
    /// caller's own workspace: another agent of the same name keeps its tabs elsewhere); returns the
    /// tabs it held and the tabs it opened itself (its own, which `release` closes; a tab of the
    /// person's it held is only handed back).
    func release(_ agent: String, within scope: Set<String>? = nil) -> (held: [String], opened: [String]) {
        var held: [String] = []
        for (tab, lease) in leases where lease.agent == agent && (scope?.contains(tab) ?? true) {
            held.append(tab)
        }
        held.sort()
        for tab in held { leases.removeValue(forKey: tab) }
        var own: [String] = []
        if let agentOpened = opened[agent] {
            var kept: [String] = []
            kept.reserveCapacity(agentOpened.count)
            for tab in agentOpened {
                if scope?.contains(tab) ?? true {
                    own.append(tab)
                } else {
                    kept.append(tab)
                }
            }
            opened[agent] = kept.isEmpty ? nil : kept
        }
        return (held, own)
    }
}
