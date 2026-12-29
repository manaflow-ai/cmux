public import Foundation

/// Whether a Cloud machine's git can borrow GitHub through the cmux GitHub App (`cmux github setup`
/// on the machine: a git credential helper that asks cmux for a short-lived, one-repo token each
/// time, and stores none). Read from the API Worker's own check, `GET /v1/integrations/github/status`,
/// which says whether this deployment has the App and which team connection the person would use:
/// the same connection the token endpoint mints from, and refuses with `integration.not_found` without.
public enum CloudGitHubApp: String, Equatable, Sendable {
    /// The App is configured and the team has an active connection.
    case ready
    /// No usable connection for this team (the token endpoint's `integration.not_found`).
    case notConnected = "not_connected"
    /// Linked, but GitHub no longer honors it: the installation was suspended or uninstalled (`needs_reauth`).
    /// ``reauthDetail(status:body:)`` is the server's reason when it gave one, ``configureURL(status:body:)`` the
    /// installation's settings page when it named one (a suspended install is fixed there, not by a new Connect).
    case needsReauth = "needs_reauth"
    /// A link is under way: the connection is `pending`, waiting for the person to finish on GitHub.
    case linking
    /// The connection is in the server's `error` state.
    case error
    /// This deployment has no cmux GitHub App.
    case notConfigured = "not_configured"
    /// The check did not answer (signed out, offline, or the Worker could not check).
    case unknown

    /// The status route's answer: `{configured, app_slug, connection: {status, …} | null}`, else
    /// `{error: {code, message}}`.
    public init(status: Int, body: Data) {
        self = Self.parseStatus(status: status, body: body).app
    }

    private static func parseStatus(status: Int, body: Data) -> (app: CloudGitHubApp, object: [String: Any]?) {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        guard (200..<300).contains(status), let object else {
            let code = (object?["error"] as? [String: Any])?["code"] as? String
            return (code == "integration.not_found" ? .notConnected : .unknown, object)
        }
        guard let configured = object["configured"] as? Bool else { return (.unknown, object) }
        guard configured else { return (.notConfigured, object) }
        // A configured deployment names its App; an answer that does not is not this route's.
        guard let slug = object["app_slug"] as? String, !CloudGitHubFastPath.trimWhitespacesAndNewlines(slug).isEmpty else {
            return (.unknown, object)
        }
        // The team policy disallows GitHub: the App mints nothing, so the helper must not replace
        // the machine's own sign-in. An older Worker that does not say is allowed, as before.
        guard object["allowed"] as? Bool != false else { return (.unknown, object) }
        let connection = object["connection"] as? [String: Any]
        return (Self.state(ofConnection: connection?["status"] as? String), object)
    }

    /// The state of a connection's server `status`: each of `needs_reauth`, `pending` and `error` is its own, and any
    /// other (none, `revoked`, `expired`, a status this build does not know) is not connected.
    static func state(ofConnection status: String?) -> CloudGitHubApp {
        switch status {
        case "active": .ready
        case "needs_reauth": .needsReauth
        case "pending": .linking
        case "error": .error
        default: .notConnected
        }
    }

    private static func reauthDetail(from object: [String: Any]) -> String? {
        guard let connection = object["connection"] as? [String: Any] else { return nil }
        let raw = (connection["status_detail"] as? String) ?? (connection["detail"] as? String) ?? ""
        let text = CloudGitHubFastPath.trimWhitespacesAndNewlines(raw)
        return text.isEmpty ? nil : (text.utf8.count <= 200 ? text : String(text.prefix(200)))
    }

    /// The server's own words for why the connection needs to be linked again (`status_detail`, else `detail`), trimmed
    /// and capped; nil when the body gives none or the connection is not ``needsReauth``. The status route sends none
    /// today; a Worker that adds one shows it.
    public static func reauthDetail(status: Int, body: Data) -> String? {
        let parsed = parseStatus(status: status, body: body)
        guard parsed.app == .needsReauth, let object = parsed.object else { return nil }
        return reauthDetail(from: object)
    }

    /// The route's path for `team` (a `team_…` id); nil for anything else, so no other text reaches the URL.
    /// Rust's rule (cmux-cloud-machine `github::path`, op `cloud_model_github_path`).
    public static func path(team: String) -> String? {
        struct Request: Encodable { var team: String }
        struct Reply: Decodable { var path: String? }
        return CloudMachineRules().call("cloud_model_github_path", Request(team: team), as: Reply.self)?.path
    }

    /// Only the pages `integration.connect` answers may open: the App's installation page
    /// (https://github.com/apps/<slug>/installations/new, or `/new/permissions` preselecting the repository's owner), or,
    /// for a repository whose owner has the App installed already, GitHub's authorize page
    /// (https://github.com/login/oauth/authorize), which comes back with a code and no install step (#55104).
    public static func installationURL(_ raw: String) -> URL? {
        gitHubPage(raw, validatePath: CloudGitHubFastPath.isValidInstallationPath)
    }

    private static func configureURL(app: CloudGitHubApp, object: [String: Any]) -> URL? {
        // An uninstalled App has no settings page left: only a suspension is lifted there.
        guard app == .ready || (app == .needsReauth && reauthDetail(from: object).map({ !CloudGitHubFastPath.containsASCIIIgnoreCase($0, lowerLiteral: "uninstall") }) ?? true),
              let raw = (object["connection"] as? [String: Any])?["configure_url"] as? String else { return nil }
        return gitHubPage(raw, validatePath: CloudGitHubFastPath.isValidConfigurePath)
    }

    /// A ready (or suspended, ``needsReauth``) connection's installation settings (`connection.configure_url`), where the
    /// person adds repositories or lifts a suspension: https://github.com/settings/installations/N, or
    /// /organizations/<org>/settings/installations/N. Nil for any other state, when an older Worker does not say, or for
    /// any other page.
    public static func configureURL(status: Int, body: Data) -> URL? {
        let parsed = parseStatus(status: status, body: body)
        guard let object = parsed.object else { return nil }
        return configureURL(app: parsed.app, object: object)
    }

    /// Settings' Reconfigure for a ready connection: its installation settings (``configureURL(status:body:)``), where
    /// the person changes which repositories the App reaches, else the App's own installation chooser on GitHub
    /// (https://github.com/apps/<slug>/installations/new, no `state`), which lists each account and org the App is on
    /// with Configure. Nil when not ready, or when the answer names no usable App slug.
    public static func reconfigureURL(status: Int, body: Data) -> URL? {
        let parsed = parseStatus(status: status, body: body)
        guard let object = parsed.object else { return nil }
        if let page = configureURL(app: parsed.app, object: object) { return page }
        guard parsed.app == .ready,
              let slug = object["app_slug"] as? String,
              CloudGitHubFastPath.isValidAppSlug(slug) else { return nil }
        return installationURL("https://github.com/apps/\(slug)/installations/new")
    }

    /// The `exp` of the signed `state` an installation page carries; nil when it carries none. Only a cache hint:
    /// the API verifies the state on completion.
    public static func authorizationExpiry(_ url: URL) -> Date? {
        guard let token = CloudGitHubFastPath.queryValue(named: "state", in: url),
              let claims = CloudGitHubFastPath.decodeJWTClaims(token, omitEmptyParts: true),
              let expires = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: expires)
    }

    /// `raw` when it is an https://github.com page whose path matches `validatePath`, with no user, password or port.
    private static func gitHubPage(_ raw: String, validatePath: (String) -> Bool) -> URL? {
        guard let url = URL(string: raw), url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        guard validatePath(url.path) else { return nil }
        return url
    }
}

extension CloudOwnerAPIClient {
    /// `GET /v1/integrations/github/status?team=` with the person's own session: whether `team`'s
    /// Cloud machines can use the cmux GitHub App. Never throws: a check that does not answer is
    /// ``CloudGitHubApp/unknown``, and the caller falls back to the machine's own GitHub sign-in.
    public func gitHubApp(team: String) async -> CloudGitHubApp {
        await gitHubAppStatus(team: team).app
    }
}

nonisolated enum CloudGitHubFastPath {
    @inline(__always)
    static func isAlnumOrHyphen(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x2D
    }

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    static func trimWhitespacesAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) { end = prev }
            else if b >= 0x80 { return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    /// Matches `^[A-Za-z0-9-]{1,100}$`.
    static func isValidAppSlug(_ slug: String) -> Bool {
        let utf8 = slug.utf8
        guard utf8.count >= 1 && utf8.count <= 100 else { return false }
        for b in utf8 where !isAlnumOrHyphen(b) { return false }
        return true
    }

    private static func matchesBytes(_ bytes: [UInt8], at offset: Int, literal: StaticString) -> Bool {
        let m = literal.utf8CodeUnitCount
        guard offset + m <= bytes.count else { return false }
        return literal.withUTF8Buffer { nb in
            var k = 0
            while k < m { if bytes[offset + k] != nb[k] { return false }; k += 1 }
            return true
        }
    }

    /// Matches `^(/apps/[A-Za-z0-9-]+/installations/new(/permissions)?|/login/oauth/authorize)$`.
    static func isValidInstallationPath(_ path: String) -> Bool {
        if path == "/login/oauth/authorize" { return true }
        let bytes = Array(path.utf8)
        let n = bytes.count
        guard n >= 25, matchesBytes(bytes, at: 0, literal: "/apps/") else { return false }
        var i = 6
        while i < n && isAlnumOrHyphen(bytes[i]) { i += 1 }
        guard i > 6 else { return false }
        let rem = n - i
        guard (rem == 18 || rem == 30), matchesBytes(bytes, at: i, literal: "/installations/new") else { return false }
        return rem == 18 || matchesBytes(bytes, at: i + 18, literal: "/permissions")
    }

    /// Matches `^(/organizations/[A-Za-z0-9-]+)?/settings/installations/[0-9]+$`.
    static func isValidConfigurePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        let n = bytes.count
        var i = 0
        if n >= 16 && matchesBytes(bytes, at: 0, literal: "/organizations/") {
            i = 15
            let orgStart = i
            while i < n && isAlnumOrHyphen(bytes[i]) { i += 1 }
            guard i > orgStart else { return false }
        }
        guard i + 25 <= n, matchesBytes(bytes, at: i, literal: "/settings/installations/") else { return false }
        i += 24
        guard i < n else { return false }
        while i < n {
            guard bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return false }
            i += 1
        }
        return true
    }

    /// Single-pass base64url decoder matching `Data(base64Encoded:)` with `=` padding.
    static func decodeBase64URL(_ slice: Substring) -> Data? {
        let bytes = Array(slice.utf8)
        let n = bytes.count
        let total = n + (4 - n % 4) % 4
        if total == 0 { return Data() }
        var out = [UInt8]()
        out.reserveCapacity((total / 4) * 3)
        @inline(__always) func val(_ b: UInt8) -> UInt8? {
            if b >= 0x41 && b <= 0x5A { return b &- 0x41 }
            if b >= 0x61 && b <= 0x7A { return b &- 0x61 &+ 26 }
            if b >= 0x30 && b <= 0x39 { return b &- 0x30 &+ 52 }
            if b == 0x2B || b == 0x2D { return 62 }
            if b == 0x2F || b == 0x5F { return 63 }
            return nil
        }
        var i = 0
        while i < total {
            let b0 = i < n ? bytes[i] : 0x3D, b1 = i + 1 < n ? bytes[i + 1] : 0x3D
            let b2 = i + 2 < n ? bytes[i + 2] : 0x3D, b3 = i + 3 < n ? bytes[i + 3] : 0x3D
            guard let v0 = val(b0), let v1 = val(b1) else { return nil }
            out.append((v0 << 2) | (v1 >> 4))
            if b2 == 0x3D {
                guard b3 == 0x3D && i + 4 == total else { return nil }
            } else {
                guard let v2 = val(b2) else { return nil }
                out.append((v1 << 4) | (v2 >> 2))
                if b3 == 0x3D {
                    guard i + 4 == total else { return nil }
                } else {
                    guard let v3 = val(b3) else { return nil }
                    out.append((v2 << 6) | v3)
                }
            }
            i += 4
        }
        return Data(out)
    }

    static func decodeJWTClaims(_ state: String, omitEmptyParts: Bool) -> [String: Any]? {
        let utf8 = state.utf8
        let payloadSlice: Substring
        if !omitEmptyParts {
            guard let d1 = utf8.firstIndex(of: 0x2E) else { return nil }
            let after1 = utf8.index(after: d1)
            guard let d2 = utf8[after1...].firstIndex(of: 0x2E) else { return nil }
            let after2 = utf8.index(after: d2)
            guard utf8[after2...].firstIndex(of: 0x2E) == nil else { return nil }
            payloadSlice = state[after1..<d2]
        } else {
            let parts = state.split(separator: ".")
            guard parts.count == 3 else { return nil }
            payloadSlice = parts[1]
        }
        guard let data = decodeBase64URL(payloadSlice) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func queryValue(named name: StaticString, in url: URL) -> String? {
        guard let query = url.query else { return nil }
        if query.utf8.contains(0x25) {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { item in
                name.withUTF8Buffer { nb in
                    let u = item.name.utf8
                    guard u.count == nb.count else { return false }
                    var i = u.startIndex, k = 0
                    while k < nb.count { if u[i] != nb[k] { return false }; u.formIndex(after: &i); k += 1 }
                    return true
                }
            })?.value
        }
        let utf8 = query.utf8, nameLen = name.utf8CodeUnitCount
        var pos = utf8.startIndex
        while pos < utf8.endIndex {
            var amp = pos
            while amp < utf8.endIndex && utf8[amp] != 0x26 { utf8.formIndex(after: &amp) }
            let pair = query[pos..<amp], pu = pair.utf8
            if pu.count >= nameLen {
                let matchesName = name.withUTF8Buffer { nb in
                    var i = pu.startIndex, k = 0
                    while k < nameLen { if pu[i] != nb[k] { return false }; pu.formIndex(after: &i); k += 1 }
                    return true
                }
                if matchesName {
                    let afterName = pu.index(pu.startIndex, offsetBy: nameLen)
                    if afterName == pu.endIndex { return nil }
                    if pu[afterName] == 0x3D { return String(pair[pu.index(after: afterName)...]) }
                }
            }
            pos = amp < utf8.endIndex ? utf8.index(after: amp) : utf8.endIndex
        }
        return nil
    }
}
