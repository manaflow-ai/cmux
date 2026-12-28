public import CmuxNextBrowserImport
public import CmuxNextCompat
public import CmuxNextWakeups
import Foundation

/// Imported cookies go to the target profile's Chromium cookie jar
/// (`CEFEngine.importCookies`, CefCookieManager::SetCookie per cookie). A
/// target id that is not a browser profile goes to the default profile.
public struct ChromiumCookieDestination: CookieDestination {
    let write: @MainActor @Sendable ([ChromiumCookieWrite], BrowserProfileID) async throws -> ChromiumCookieWriteResult

    /// Creates the destination over `write` (the App's `CEFEngine.importCookies`).
    public init(write: @escaping @MainActor @Sendable ([ChromiumCookieWrite], BrowserProfileID) async throws -> ChromiumCookieWriteResult) {
        self.write = write
    }

    public func setCookies(_ cookies: [ImportedCookie], profileID: String) async throws -> CookieWriteResult {
        let profile = Self.engineProfile(for: profileID) ?? .default
        let writes = cookies.compactMap(Self.write(for:))
        let result: ChromiumCookieWriteResult
        do {
            result = try await write(writes, profile)
        } catch is any BrowserStoreUnavailableError {
            throw CookieImportError.storeUnavailable
        }
        return CookieWriteResult(written: result.written, rejected: result.rejected + cookies.count - writes.count)
    }

    /// `default` -> `BrowserProfileID.default`; a lowercase UUID -> that UUID; anything else -> nil.
    private nonisolated static func engineProfile(for wireID: String) -> BrowserProfileID? {
        if wireID == "default" { return .default }
        guard wireID == wireID.lowercased(), let uuid = UUID(uuidString: wireID) else { return nil }
        return BrowserProfileID(rawValue: uuid)
    }

    /// Nil when the cookie has no usable URL (an empty or invalid domain).
    public nonisolated static func write(for cookie: ImportedCookie) -> ChromiumCookieWrite? {
        guard !cookie.host.isEmpty, let url = cookie.url else { return nil }
        let sameSite: ChromiumCookieWrite.SameSite = switch cookie.sameSite {
        case .unspecified: .unspecified
        case .none: .noRestriction
        case .lax: .lax
        case .strict: .strict
        }
        // CEF makes any non-empty domain a domain cookie. Preserve a source host-only cookie by
        // supplying only its URL, as CEFCookieStore.set does; a leading dot remains domain-scoped.
        let domain = cookie.domain.hasPrefix(".") ? cookie.domain : ""
        return ChromiumCookieWrite(url: url, name: cookie.name, value: cookie.value, domain: domain, path: cookie.path,
                                   secure: cookie.secure, httpOnly: cookie.httpOnly, sameSite: sameSite,
                                   expires: cookie.expires, created: cookie.created, lastAccess: cookie.lastAccess,
                                   partitionTopLevelSite: cookie.partitionTopLevelSite,
                                   hasCrossSiteAncestor: cookie.hasCrossSiteAncestor)
    }
}
