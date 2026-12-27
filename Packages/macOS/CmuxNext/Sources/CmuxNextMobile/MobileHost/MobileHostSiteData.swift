public import Foundation
import CmuxNextCompat

/// A Rust-authorized Open on iPhone request. Rust owns site and peer policy.
public struct MobileHostSiteDataRequest: Sendable, Equatable {
    public let request: UInt64
    public let surface: UInt64
    public let site: String
    public let url: String

    public init(request: UInt64, surface: UInt64, site: String, url: String) {
        self.request = request
        self.surface = surface
        self.site = site
        self.url = url
    }
}

/// An engine snapshot, carried only over hostd's private stdin. Never retained or logged.
/// Rust filters the snapshot and caps expiry before sending it to the paired phone.
public struct MobileHostSiteData: Encodable, Sendable, CustomStringConvertible {
    public struct Cookie: Encodable, Sendable, CustomStringConvertible {
        public let name: String
        public let value: String
        public let domain: String
        public let path: String
        public let expiresMS: Int64?
        public let secure: Bool
        public let httpOnly: Bool
        public let sameSite: String?
        /// CHIPS: the top-level site whose pages see the cookie (``BrowserCookie/partitionSite``); Rust decides whether
        /// it goes, and never sends the phone a cookie of another site's partition as an ordinary one.
        public let partitionSite: String?
        public let partitionCrossSiteAncestor: Bool

        public init(name: String, value: String, domain: String, path: String, expiresMS: Int64?,
                    secure: Bool, httpOnly: Bool, sameSite: String?,
                    partitionSite: String? = nil, partitionCrossSiteAncestor: Bool = false) {
            self.name = name
            self.value = value
            self.domain = domain
            self.path = path
            self.expiresMS = expiresMS
            self.secure = secure
            self.httpOnly = httpOnly
            self.sameSite = sameSite
            self.partitionSite = partitionSite
            self.partitionCrossSiteAncestor = partitionCrossSiteAncestor
        }

        enum CodingKeys: String, CodingKey {
            case name, value, domain, path, secure
            case expiresMS = "expires_ms", httpOnly = "http_only", sameSite = "same_site"
            case partitionSite = "partition_site", partitionCrossSiteAncestor = "partition_cross_site_ancestor"
        }

        public var description: String { "MobileHostSiteData.Cookie(<redacted>)" }
    }

    public struct StorageArea: Encodable, Sendable, CustomStringConvertible {
        public let origin: String
        public let items: [[String]]

        public init(origin: String, items: [[String]]) {
            self.origin = origin
            self.items = items
        }

        public var description: String { "MobileHostSiteData.StorageArea(<redacted>)" }
    }

    public let profileID: String
    public let agentsProfile: Bool
    public let incognito: Bool
    public let cookies: [Cookie]
    public let localStorage: [StorageArea]
    /// The tab's `sessionStorage` (some sites keep the signed-in account or tenant of a tab there).
    public let sessionStorage: [StorageArea]

    public init(profileID: String, agentsProfile: Bool, incognito: Bool, cookies: [Cookie], localStorage: [StorageArea],
                sessionStorage: [StorageArea] = []) {
        self.profileID = profileID
        self.agentsProfile = agentsProfile
        self.incognito = incognito
        self.cookies = cookies
        self.localStorage = localStorage
        self.sessionStorage = sessionStorage
    }

    enum CodingKeys: String, CodingKey {
        case profileID = "profile_id", agentsProfile = "agents_profile", incognito, cookies
        case localStorage = "local_storage", sessionStorage = "session_storage"
    }

    /// The same cookies with no page storage.
    var cookiesOnly: MobileHostSiteData {
        .init(profileID: profileID, agentsProfile: agentsProfile, incognito: incognito, cookies: cookies, localStorage: [])
    }

    public var description: String { "MobileHostSiteData(<redacted>)" }
}

extension MobileHostLaunch {
    /// The person's `mobile.siteDataHandoff` switch. Only an app that can export site data sends it:
    /// hostd lists `site-data-switch-v1` once it hears this line, on or off.
    public static func siteDataHandoffLine(enabled: Bool) -> Data {
        anyLine(["type": "site_data_handoff", "enabled": enabled])
    }

    public static func siteDataFailedLine(request: UInt64) -> Data {
        // Engine errors can contain page data. Keep the failure constant and never log them.
        anyLine(["type": "site_data_failed", "request": request, "reason": "site data unavailable"])
    }

    public static func siteDataLine(request: UInt64, data: MobileHostSiteData) -> Data? {
        struct Reply: Encodable {
            let type = "site_data"
            let request: UInt64
            let data: MobileHostSiteData
        }
        guard var line = try? JSONCoders.encode(Reply(request: request, data: data)) else { return nil }
        if line.count > 2 * 1024 * 1024 {
            // Page storage over the line's limit never costs the person the sign-in's cookies.
            guard !data.cookies.isEmpty, !(data.localStorage.isEmpty && data.sessionStorage.isEmpty) else { return nil }
            return siteDataLine(request: request, data: data.cookiesOnly)
        }
        line.append(0x0a)
        return line
    }
}
