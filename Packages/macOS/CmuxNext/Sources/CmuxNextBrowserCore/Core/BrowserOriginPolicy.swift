public import Foundation

/// The locks of classic cmux's browser, which 2.0 keeps under the same names: `BrowserURLAllowlist`,
/// `BrowserAllowLocalhost`, `BrowserAllowLocalFiles`, and the cmux browser turned off. They hold for
/// a page's own address (a main-frame load), beside ``BrowserURLFilter``: a page must pass both.
///
/// An allowlist rule is `[http://|https://]host[:port]`. `example.com` matches only itself,
/// `*.example.com` only its subdomains. This Mac's own addresses (`localhost`) need no rule.
///
/// ```swift
/// let policy = BrowserOriginPolicy(allowlist: ["*.example.com"])
/// policy.blocks(URL(string: "https://docs.example.com")!)  // false
/// policy.blocks(URL(string: "https://example.com")!)       // true
/// ```
public nonisolated struct BrowserOriginPolicy: Sendable, Hashable {
    /// Every page loads.
    public static let none = BrowserOriginPolicy()

    /// The pages that may load; nil when nothing lists them. A list with no readable rule allows none.
    let rules: [Rule]?
    let allowsLocalhost: Bool
    let allowsLocalFiles: Bool
    let browserOff: Bool

    /// - Parameters:
    ///   - allowlist: The administrator's rules, nil for no list. Each entry may hold several rules,
    ///     separated by commas, semicolons, tabs or line breaks. A rule it cannot read matches nothing.
    ///   - browserOff: The cmux browser is turned off: only cmux's own pages load.
    public init(allowlist: [String]? = nil, allowsLocalhost: Bool = true, allowsLocalFiles: Bool = true, browserOff: Bool = false) {
        rules = allowlist?.flatMap { $0.components(separatedBy: CharacterSet(charactersIn: ",;\n\r\t")) }.compactMap(Rule.init)
        self.allowsLocalhost = allowsLocalhost
        self.allowsLocalFiles = allowsLocalFiles
        self.browserOff = browserOff
    }

    /// Whether the organization blocks a page at `url`.
    public func blocks(_ url: URL) -> Bool {
        guard self != .none, let scheme = url.scheme?.lowercased(), !Self.ownSchemes.contains(scheme) else { return false }
        if browserOff { return true }
        if scheme == "file" { return !allowsLocalFiles || (rules != nil && !Self.isLocalFile(url)) }
        let loopback = Self.loopback.contains { $0.matches(url) }
        if loopback { return !allowsLocalhost }
        guard let rules else { return false }
        return !rules.contains { $0.matches(url) }
    }

    /// cmux's and the engine's own pages, which are not web pages.
    private static let ownSchemes: Set<String> = [
        "about", "cmux", "cmux-page", "chrome", "chrome-error", "chrome-extension", "chrome-native", "chrome-search",
        "chrome-untrusted", "devtools",
    ]
    private static let loopback = ["localhost", "*.localhost", "127.0.0.1", "::1", "0.0.0.0"].compactMap(Rule.init)

    /// An absolute file on this Mac, not one a server names.
    private static func isLocalFile(_ url: URL) -> Bool {
        let host = url.host()?.lowercased() ?? ""
        return url.path.hasPrefix("/") && (host.isEmpty || host == "localhost") && url.user() == nil && url.password() == nil && url.port == nil
    }

    struct Rule: Sendable, Hashable {
        let scheme: String?
        let host: String
        let port: Int?
        let subdomains: Bool

        init?(_ text: String) {
            var rest = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var scheme: String?
            if let separator = rest.range(of: "://") {
                scheme = String(rest[..<separator.lowerBound])
                guard scheme == "http" || scheme == "https" else { return nil }
                rest = String(rest[separator.upperBound...])
            }
            if rest.hasSuffix("/") { rest.removeLast() }
            let subdomains = rest.hasPrefix("*.")
            if subdomains { rest.removeFirst(2) }
            // An IPv6 address without brackets has no port.
            if !rest.hasPrefix("["), rest.count(where: { $0 == ":" }) > 1 { rest = "[\(rest)]" }
            guard !rest.isEmpty, !rest.hasSuffix(":"), !rest.contains(where: { "/?#@*\\%".contains($0) || $0.isWhitespace }),
                  let parsed = URL(string: "https://\(rest)"), let host = Self.host(of: parsed) else { return nil }
            if let port = parsed.port, !(1...65535).contains(port) { return nil }
            self.scheme = scheme
            self.host = host
            port = parsed.port
            self.subdomains = subdomains
        }

        func matches(_ url: URL) -> Bool {
            guard let urlScheme = url.scheme?.lowercased(), urlScheme == "http" || urlScheme == "https", let urlHost = Self.host(of: url) else { return false }
            if let scheme, scheme != urlScheme { return false }
            if let port, port != url.port ?? (urlScheme == "https" ? 443 : 80) { return false }
            return subdomains ? urlHost.hasSuffix(".\(host)") : urlHost == host
        }

        /// The host as compared: lowercased, without brackets or a trailing dot.
        private static func host(of url: URL) -> String? {
            guard var host = url.host()?.lowercased() else { return nil }
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            if host.hasSuffix(".") { host.removeLast() }
            return host.isEmpty ? nil : host
        }
    }
}
