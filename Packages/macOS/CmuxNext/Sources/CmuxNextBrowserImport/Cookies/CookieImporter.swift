public import Foundation
import CmuxNextCompat

/// The cookie step of an import: read one source profile's cookies with its
/// own reader (decrypting Chromium values with the source's Keychain key)
/// and hand them to the target profile's store in batches. Cookies exist
/// only in memory during this call; the result is counts.
public struct CookieImporter: Sendable {
    public var destination: any CookieDestination
    public var keys: any SafeStorageKeyProviding
    /// Cookies per `setCookies` call (bounds one shim message).
    public var batchSize = 500

    public init(destination: any CookieDestination, keys: any SafeStorageKeyProviding) {
        self.destination = destination
        self.keys = keys
    }

    /// - Parameter filter: the sites to keep (`--domain`); the default keeps every cookie.
    ///
    /// `@concurrent`: the read below blocks on the source browser's Keychain prompt (a
    /// `SecItemCopyMatching` that waits for the person). Under NonisolatedNonsendingByDefault a
    /// plain async method runs on its caller's actor, and the import service calls it from the
    /// main actor, so the whole app hung until the prompt was answered.
    @concurrent public func run(_ profile: BrowserSourceProfile, into target: String, filter: CookieDomainFilter = CookieDomainFilter([String]()),
                    now: Date = Date()) async throws -> CookieImportReport {
        // Safari's cookie store needs Full Disk Access: read here, else by the helper under its own grant.
        var safari: ProtectedFileReader.Read?
        if let file = Self.safariCookieFile(profile) { safari = await ProtectedFileReader.shared.read(file) }
        let read = try Self.read(profile, keys: keys, now: now, safariCookies: safari)
        var report = CookieImportReport(undecryptable: read.undecryptable, partitioned: read.partitioned, expired: read.expired)
        let cookies = filter.keepsAll ? read.cookies : read.cookies.filter(filter.keeps)
        var start = 0
        while start < cookies.count { // wakeup-allow: bounded by the cookie count
            try Task.checkCancellation()
            let slice = Array(cookies[start..<min(start + batchSize, cookies.count)])
            let written = try await destination.setCookies(slice, profileID: target)
            report.written += written.written
            report.rejected += written.rejected
            start += slice.count
        }
        return report
    }

    /// Reads (and decrypts) the cookies of one profile. Blocks on the
    /// Keychain prompt for Chromium browsers.
    /// Safari's cookie store for `profile` (`path` is ~/Library/Safari; the store is in Safari's container).
    static func safariCookieFile(_ profile: BrowserSourceProfile) -> URL? {
        guard profile.browser.family == .safari, let relative = profile.browser.safariCookieFile else { return nil }
        return profile.path.deletingLastPathComponent().deletingLastPathComponent().appending(path: relative)
    }

    /// - Parameter safariCookies: Safari's store, already read (``ProtectedFileReader``); nil reads it here.
    static func read(_ profile: BrowserSourceProfile, keys: any SafeStorageKeyProviding, now: Date,
                     safariCookies: ProtectedFileReader.Read? = nil) throws -> CookieReadResult {
        #if CMUX_NO_BROWSER_DATA_IMPORT || CMUX_NO_COOKIE_IMPORT
        // The cx-f58x notary test builds read no other browser's cookie files
        // (CMUX_NO_COOKIE_IMPORT is the cookies-only notary bisect build).
        throw CookieImportError.refused
        #else
        let browser = profile.browser
        if browser.refusesSessionData { throw CookieImportError.refused }
        switch browser.family {
        case .chromium:
            guard let file = BrowserSourceDetector.chromiumCookieFile(profile.path), let service = browser.safeStorageService else {
                return CookieReadResult(cookies: [])
            }
            // The cookie crypto takes `Data` (one short-lived copy of the key, freed after this read).
            let password = try keys.password(service: service, account: browser.safeStorageAccount).withUnsafeBytes { Data($0) }
            return try ChromiumCookieReader().read(file, crypto: ChromiumCookieCrypto(safeStoragePassword: password), now: now)
        case .firefox:
            return try FirefoxCookieReader().read(profile.path.appending(path: "cookies.sqlite"), now: now)
        case .safari:
            guard let file = safariCookieFile(profile) else { return CookieReadResult(cookies: []) }
            switch safariCookies {
            case .data(let data): return try SafariBinaryCookies().parse(data, now: now)
            case .denied: throw CookieImportError.needsFullDiskAccess
            case .missing: return CookieReadResult(cookies: [])
            case nil: break
            }
            switch FileAccess.probe(file) {
            case .denied: throw CookieImportError.needsFullDiskAccess
            case .missing: return CookieReadResult(cookies: [])
            case .readable: return try SafariBinaryCookies().parse(Data(contentsOf: file), now: now)
            }
        case .webkit, .other:
            // WebKit apps (Orion, ChatGPT Classic): the cookie store detection found for the app.
            guard let file = profile.cookiesFile else { throw CookieImportError.malformed(browser.displayName) }
            switch FileAccess.probe(file) {
            case .denied: throw CookieImportError.needsFullDiskAccess
            case .missing: return CookieReadResult(cookies: [])
            case .readable: return try SafariBinaryCookies().parse(Data(blockingContentsOf: file), now: now)
            }
        }
        #endif
    }
}
