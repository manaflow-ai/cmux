import Foundation

/// Browser grants (RFD 0125 D9): the daemon owns the `browser_grants` table (D7.2); the app reads
/// the live leases for the site-info popover's "Agents on this site" and the profile menu, and
/// revokes one from its row.
extension StateResourceClient {
    /// `browser.grant.list {site}`: `{grants, site, site_default}`, the live leases on `site` (a host,
    /// a URL or a registrable domain), each `{id, holder, tier, expires_in_ms, ...}`, the one that ends first on top.
    public func browserGrants(site: String) async throws -> JSONValue {
        try await browserGrantList(["site": .string(site)])
    }

    /// `browser.grant.list {profile}`: `{grants}`, the live leases of one browser profile.
    public func browserGrants(profile: String) async throws -> JSONValue {
        try await browserGrantList(["profile": .string(profile)])
    }

    /// `browser.grant.revoke {id}`: `{id, site, revoked_at, changed}` (`changed` false: it had ended already).
    public func revokeBrowserGrant(_ id: String) async throws -> JSONValue {
        try await stateMutation("browser.grant.revoke", ["id": .string(id)])
    }

    private func browserGrantList(_ params: [String: JSONValue]) async throws -> JSONValue {
        try await connection.resourceRequest({ id in
            ResourceRequestEnvelope(id: id, operation: "browser.grant.list", params: params, idempotencyKey: nil)
        }, as: JSONValue.self)
    }
}
