public import Foundation

/// "Agents on this site" (RFD 0125 D9): the live browser grants (D7.2) on the bubble's site, as the
/// daemon's `browser.grant.list {site}` answers them, and the site's default for an agent that holds
/// no lease. The daemon filters and orders the rows (live only, the one that ends first on top) and
/// counts each one's time left, so the bubble does no lease math.
public nonisolated struct PageInfoAgents: Hashable, Sendable {
    /// One lease: who holds it, at what tier, for how long more.
    public struct Row: Hashable, Sendable {
        public var id: String
        /// The agent, session or workspace the grant names.
        public var holder: String
        /// `read` or `act`.
        public var tier: String
        public var expiresInMs: Int64

        public init(id: String, holder: String, tier: String, expiresInMs: Int64) {
            self.id = id
            self.holder = holder
            self.tier = tier
            self.expiresInMs = expiresInMs
        }
    }

    /// What an agent with no lease gets on the site.
    public enum SiteDefault: String, Hashable, Sendable {
        case never, ask, read
    }

    public var rows: [Row]
    public var siteDefault: SiteDefault

    public init(rows: [Row], siteDefault: SiteDefault) {
        self.rows = rows
        self.siteDefault = siteDefault
    }

    /// The same table without the lease `id` (its Revoke ran).
    public func revoking(_ id: String) -> PageInfoAgents {
        PageInfoAgents(rows: rows.filter { $0.id != id }, siteDefault: siteDefault)
    }
}

/// Where the bubble's agent rows come from: the App reads the daemon's browser grants, and nil
/// (the `browser.siteInfo.agentRows` setting off, no daemon, a failed read) draws no section.
@MainActor public protocol PageInfoAgentSource: AnyObject {
    /// The live grants on `host`.
    func agents(onSite host: String) async -> PageInfoAgents?
    /// Ends grant `id` (`browser.grant.revoke`); false when the daemon refused or is gone.
    func revokeGrant(_ id: String) async -> Bool
}

/// The three looks of the section (the D9 gallery): `rows` (a caption, one row per lease with
/// Revoke, then the default row), `captionDefault` (the default in the caption, no default row) and
/// `compact` (no caption; the tier beside the agent's name).
public nonisolated enum PageInfoAgentStyle: String, CaseIterable, Hashable, Sendable {
    case rows, captionDefault, compact
}
