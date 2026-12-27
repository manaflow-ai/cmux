public import Foundation

/// One cookie of a tab's profile, as automation reads and writes it.
public nonisolated struct BrowserCookie: Sendable, Hashable {
    public var name: String
    public var value: String
    /// A leading dot makes a domain cookie; without one it is host-only.
    public var domain: String
    public var path: String
    /// Nil for a session cookie.
    public var expires: Date?
    public var secure: Bool
    public var httpOnly: Bool
    /// Engine-provided SameSite attribute (`lax`, `strict`, or `none`), nil if absent.
    public var sameSite: String?
    /// CHIPS: the top-level site whose pages see this cookie (`https://example.com`); nil for an ordinary cookie, and
    /// empty when the engine hides the partition. A reader must not take a partitioned cookie for an ordinary one.
    public var partitionSite: String?
    /// The partition is for frames with another site between them and the top (CHIPS' ancestor bit).
    public var partitionCrossSiteAncestor: Bool

    public init(name: String, value: String, domain: String, path: String, expires: Date?, secure: Bool, httpOnly: Bool, sameSite: String? = nil,
                partitionSite: String? = nil, partitionCrossSiteAncestor: Bool = false) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.secure = secure
        self.httpOnly = httpOnly
        self.sameSite = sameSite?.lowercased()
        self.partitionSite = partitionSite
        self.partitionCrossSiteAncestor = partitionCrossSiteAncestor
    }
}
