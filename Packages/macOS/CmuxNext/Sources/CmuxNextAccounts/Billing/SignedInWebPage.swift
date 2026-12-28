public import CmuxNextBrowser; public import CmuxNextWakeups
import CmuxNextBrowserImport
public import CmuxNextCloud
public import CmuxNextCompat
public import Foundation

/// Opens cmux's own site signed in (Leo, 2026-12-01: "trying it out as a first-time user, as an individual
/// user, or as a team"; the walkthrough found the web asking a person who had just signed in to the app to
/// sign in again). Every page of the sign-in web origin that opens in a cmux browser tab goes through here,
/// because every such open goes through `LinkRouter`'s `prepareCmuxPage` (billing, checkout, pricing, team
/// pages, a link in a chat, Help's pages): the bundled `cmux cloud web-session` (cmux-tui; the rules are
/// cmux-cloud-config `web_session`) mints the browser its own session and trades it for the web's cookies,
/// which go into the tab's profile before the page loads. Anything else, and any step that fails, opens the
/// page as it is.
@MainActor
public struct SignedInWebPage {
    /// One cookie of the web's answer, as `cmux cloud web-session` writes it.
    public nonisolated struct Cookie: Decodable, Equatable, Sendable {
        public var name: String, value: String, domain: String?, path: String, secure: Bool, httpOnly: Bool
        public var sameSite: String?, expiresAt: Double?

        public init(name: String, value: String, domain: String?, path: String, secure: Bool, httpOnly: Bool, sameSite: String?, expiresAt: Double?) {
            (self.name, self.value, self.domain, self.path, self.secure, self.httpOnly) = (name, value, domain, path, secure, httpOnly)
            (self.sameSite, self.expiresAt) = (sameSite, expiresAt)
        }
    }

    /// What `cmux cloud web-session` answered: cookies to write, or nothing (open the page as it is).
    nonisolated struct Answer: Decodable {
        var kind: String
        var cookies: [Cookie]?
    }

    /// The facts the CLI reads (cmux-cloud-config `web_session::Facts`) and the app's tokens.
    public nonisolated struct Request: Encodable, Sendable {
        public var authWebOrigin: String, url: String, signedIn: Bool, stackProjectId: String, bundleId: String
        public var cookieNames: [String], accessToken: String, refreshToken: String

        public init(authWebOrigin: String, url: String, signedIn: Bool, stackProjectId: String, bundleId: String,
                    cookieNames: [String], accessToken: String, refreshToken: String) {
            (self.authWebOrigin, self.url, self.signedIn, self.stackProjectId, self.bundleId) = (authWebOrigin, url, signedIn, stackProjectId, bundleId)
            (self.cookieNames, self.accessToken, self.refreshToken) = (cookieNames, accessToken, refreshToken)
        }
    }

    /// The sign-in web origin (cmux.com in production).
    let web: URL
    let signedIn: @MainActor () -> Bool
    /// The request for `url` with the profile's cookie names; nil when the app has no tokens.
    let request: @MainActor (_ url: URL, _ cookieNames: [String]) async -> Request?
    /// The names of the unexpired cookies `profile` holds for `host`.
    let cookieNames: @MainActor (_ profile: BrowserProfileID, _ host: String) async -> [String]
    /// Runs `cmux cloud web-session` with the request; its answer line.
    let run: @MainActor (Data) async throws -> Data
    let write: @MainActor ([ChromiumCookieWrite], BrowserProfileID) async throws -> Void

    public init(web: URL, signedIn: @escaping @MainActor () -> Bool,
                request: @escaping @MainActor (_ url: URL, _ cookieNames: [String]) async -> Request?,
                cookieNames: @escaping @MainActor (_ profile: BrowserProfileID, _ host: String) async -> [String] = SignedInWebPage.profileCookieNames,
                run: @escaping @MainActor (Data) async throws -> Data,
                write: @escaping @MainActor ([ChromiumCookieWrite], BrowserProfileID) async throws -> Void) {
        (self.web, self.signedIn, self.request, self.cookieNames, self.run, self.write) = (web, signedIn, request, cookieNames, run, write)
    }

    /// Whether `url` may need a handoff: a page of the sign-in web origin while signed in. The CLI decides the rest.
    public func mayHandOff(_ url: URL) -> Bool {
        guard signedIn(), let host = url.host?.lowercased(), let webHost = web.host?.lowercased() else { return false }
        return host == webHost && url.scheme?.lowercased() == web.scheme?.lowercased() && url.port == web.port
    }

    /// Hands the app's session to `profile` for `url` when it needs one; true when cookies were written.
    @discardableResult
    public func prepare(_ url: URL, profile: BrowserProfileID) async -> Bool {
        guard mayHandOff(url), let host = url.host?.lowercased() else { return false }
        let names = await cookieNames(profile, host)
        guard let request = await request(url, names), let body = await Self.encoded(request),
              let output = try? await run(body),
              let cookies = await Self.answeredCookies(output) else { return false }
        let writes = cookies.compactMap { Self.write($0, host: host, scheme: web.scheme ?? "https") }
        guard !writes.isEmpty else { return false }
        do { try await write(writes, profile) } catch { return false }
        return true
    }

    /// `request` as the CLI reads it, encoded off the main actor.
    @concurrent nonisolated static func encoded(_ request: Request) async -> Data? {
        try? JSONCoders.encode(request)
    }

    /// The cookies of the CLI's last answer line in `output`, decoded off the main actor; nil when it answered
    /// anything but cookies (open the page as it is).
    @concurrent nonisolated static func answeredCookies(_ output: Data) async -> [Cookie]? {
        guard let line = output.split(separator: UInt8(ascii: "\n")).last(where: { !$0.isEmpty }),
              let answer = try? JSONCoders.decode(Answer.self, from: Data(line)),
              answer.kind == "cookies", let cookies = answer.cookies, !cookies.isEmpty else { return nil }
        return cookies
    }

    /// One answered cookie as the profile's Chromium jar takes it; a host-only cookie (no `Domain`) is named by its URL only.
    public nonisolated static func write(_ cookie: Cookie, host: String, scheme: String) -> ChromiumCookieWrite? {
        guard let url = URL(string: "\(scheme)://\(host)/") else { return nil }
        let sameSite: ChromiumCookieWrite.SameSite = switch cookie.sameSite {
        case "lax": .lax
        case "strict": .strict
        case "none": .noRestriction
        default: .unspecified
        }
        let domain = cookie.domain.map { $0.hasPrefix(".") ? $0 : "." + $0 } ?? ""
        return ChromiumCookieWrite(url: url, name: cookie.name, value: cookie.value, domain: domain, path: cookie.path,
                                   secure: cookie.secure, httpOnly: cookie.httpOnly, sameSite: sameSite,
                                   expires: cookie.expiresAt.map { Date(timeIntervalSince1970: $0) }, created: nil, lastAccess: nil)
    }

    /// The names of the unexpired cookies `profile`'s Chromium jar holds for `host` (never a value), read off the main actor.
    public static func profileCookieNames(_ profile: BrowserProfileID, host: String) async -> [String] {
        let file = CEFProfileStorage.forApplication(bundleIdentifier: Bundle.main.bundleIdentifier).cachePath(for: profile)
            .appending(path: "Cookies", directoryHint: .notDirectory)
        return await Task.detached(priority: .userInitiated) {
            let now = Date()
            return ChromiumCookieRows.read(file).filter { row in
                (row.host == host || (row.host.hasPrefix(".") && (host == String(row.host.dropFirst()) || host.hasSuffix(row.host))))
                    && (row.expires.map { $0 > now } ?? true)
            }.map(\.name)
        }.value
    }
}

/// The rows of a Chromium `Cookies` database read without their values: name, host (lowercased) and expiry
/// (nil: a session cookie). Empty when the file is missing or unreadable.
public nonisolated struct ChromiumCookieRows {
    public nonisolated init() {}
    public static func read(_ file: URL) -> [(name: String, host: String, expires: Date?)] {
        guard FileManager.checked.fileExists(atPath: file.path), let db = try? SQLiteSnapshot(copying: file) else { return [] }
        var rows: [(name: String, host: String, expires: Date?)] = []
        try? db.query("SELECT name, host_key, has_expires, expires_utc FROM cookies") { row in
            let expires = row.int64(2) != 0 ? chromiumDate(row.int64(3)) : nil
            rows.append((row.string(0) ?? "", (row.string(1) ?? "").lowercased(), expires))
            return true
        }
        return rows
    }

    /// Chromium's time (microseconds since 1601-01-01) as a Date.
    public static func chromiumDate(_ microseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(microseconds) / 1_000_000 - 11_644_473_600)
    }
}

extension SignedInWebPage {
    /// This app's: its sign-in (`auth`), the bundled `cmux` CLI, and `write` (the Chromium jar's `importCookies`).
    public static func live(auth: CloudAuth, write: @escaping @MainActor ([ChromiumCookieWrite], BrowserProfileID) async throws -> Void) -> SignedInWebPage {
        let configuration = auth.configuration
        return SignedInWebPage(web: configuration.authWebOrigin, signedIn: { auth.isSignedIn }, request: { url, names in
            guard let tokens = try? await auth.tokens() else { return nil }
            return Request(authWebOrigin: configuration.authWebOrigin.absoluteString, url: url.absoluteString, signedIn: auth.isSignedIn,
                           stackProjectId: configuration.stackProjectID, bundleId: configuration.bundleID ?? Bundle.main.bundleIdentifier ?? "",
                           cookieNames: names, accessToken: tokens.access, refreshToken: tokens.refresh)
        }, run: { input in
            guard let io = auth.machineIO else { throw CancellationError() }
            return try await io.webSession(input)
        }, write: write)
    }
}
