public import CmuxNextBrowser
public import CmuxNextDaemon
import Foundation

/// The site-info popover's "Agents on this site" (RFD 0125 D9) from the daemon's browser grants:
/// `browser.grant.list {site}` when the popover opens, `browser.grant.revoke` from a row's Revoke.
/// `enabled` is the `browser.siteInfo.agentRows` setting (off by default, UI hold): off reads
/// nothing and the popover draws no section.
@MainActor public final class BrowserGrantRows: PageInfoAgentSource {
    private let connection: @MainActor () -> DaemonConnection?
    private let enabled: @MainActor () -> Bool

    public init(connection: @escaping @MainActor () -> DaemonConnection?, enabled: @escaping @MainActor () -> Bool) {
        self.connection = connection
        self.enabled = enabled
    }

    public func agents(onSite host: String) async -> PageInfoAgents? {
        guard enabled(), let connection = connection() else { return nil }
        guard let answer = try? await connection.state.browserGrants(site: host) else { return nil }
        return Self.agents(answer)
    }

    public func revokeGrant(_ id: String) async -> Bool {
        guard let connection = connection() else { return false }
        return (try? await connection.state.revokeBrowserGrant(id)) != nil
    }

    /// The table from `browser.grant.list`'s answer; a row without an id or holder is skipped, an
    /// unknown default reads as Ask (what an agent with no lease gets today, D7.3).
    nonisolated static func agents(_ answer: JSONValue) -> PageInfoAgents {
        let rows = (answer["grants"]?.arrayValue ?? []).compactMap { grant -> PageInfoAgents.Row? in
            guard let id = grant["id"]?.stringValue, let holder = grant["holder"]?.stringValue else { return nil }
            return PageInfoAgents.Row(id: id, holder: holder, tier: grant["tier"]?.stringValue ?? "read",
                                      expiresInMs: millis(grant["expires_in_ms"]))
        }
        let siteDefault = answer["site_default"]?.stringValue.flatMap(PageInfoAgents.SiteDefault.init(rawValue:)) ?? .ask
        return PageInfoAgents(rows: rows, siteDefault: siteDefault)
    }

    /// A `decimal` wire value (a decimal string; a number from an older daemon also reads).
    nonisolated static func millis(_ value: JSONValue?) -> Int64 {
        value?.stringValue.flatMap { Int64($0) } ?? value?.doubleValue.map { Int64($0) } ?? 0
    }
}
