public import CmuxNextSettings
import Foundation

/// One cookie of a tab's profile, engine-neutral.
public struct BrowserPageCookie: Sendable, Hashable {
    public var name: String
    public var value: String
    /// A leading dot makes a domain cookie; without one it is host-only.
    public var domain: String
    public var path: String
    /// Unix seconds; nil for a session cookie.
    public var expires: Double?
    public var secure: Bool
    public var httpOnly: Bool

    public init(name: String, value: String, domain: String, path: String = "/", expires: Double? = nil,
                secure: Bool = false, httpOnly: Bool = false) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.secure = secure
        self.httpOnly = httpOnly
    }

    public var hostOnly: Bool { !domain.hasPrefix(".") }

    /// The domain without a domain cookie's leading dot, lowercased.
    var host: String { (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased() }

    /// The old `cmux browser cookies` shape (`hostOnly`, `httpOnly`, `session_only`).
    public var json: JSONValue {
        ["name": .string(name), "value": .string(value), "domain": .string(domain), "hostOnly": .bool(hostOnly),
         "path": .string(path), "secure": .bool(secure), "httpOnly": .bool(httpOnly), "session_only": .bool(expires == nil),
         "expires": expires.map { .number($0.rounded(.down)) } ?? .null]
    }

    /// Reads what an engine returns (`json`'s keys).
    public init?(json: JSONValue) {
        guard let name = json["name"]?.stringValue, let domain = json["domain"]?.stringValue else { return nil }
        self.init(name: name, value: json["value"]?.stringValue ?? "", domain: domain, path: json["path"]?.stringValue ?? "/",
                  expires: json["expires"]?.doubleValue, secure: json["secure"]?.boolValue ?? false,
                  httpOnly: json["httpOnly"]?.boolValue ?? json["http_only"]?.boolValue ?? false)
    }

    /// Whether a request to `url` would carry this cookie (RFC 6265 domain
    /// and path match; a secure cookie needs https; an expired one never).
    func isSent(to url: URL, now: Date) -> Bool {
        if let expires, expires <= now.timeIntervalSince1970 { return false }
        if secure {
            guard let scheme = url.scheme, Self.asciiEqualsLowercase(scheme, "https") else { return false }
        }
        guard let requestHost = url.host else { return false }
        let domainMatch = Self.matchesCookieHost(requestHost: requestHost, cookieDomain: domain, hostOnly: hostOnly)
        guard domainMatch else { return false }
        // Percent-encoded and with its trailing slash, as the request sends it.
        let encoded = url.path(percentEncoded: true)
        let requestPath = encoded.isEmpty ? "/" : encoded
        return Self.matchesCookiePath(requestPath: requestPath, cookiePath: path)
    }

    /// Whether the cookie is the site's: the host's own, a parent domain's
    /// (which the host gets) or a subdomain's. A browser never stores a
    /// cookie for a public suffix, so no other site matches.
    func isOnSite(_ site: String) -> Bool {
        let dom = Self.trimLeadingDotSlice(domain)
        guard !dom.isEmpty else { return false }
        let sUTF8 = site.utf8
        if Self.isAllASCII(dom) && Self.isAllASCII(sUTF8) {
            return Self.asciiLowercasedEqualsExact(dom, sUTF8)
                || Self.asciiExactHasDotLowercasedSuffix(sUTF8, suffix: dom)
                || Self.asciiLowercasedHasDotExactSuffix(dom, suffix: sUTF8)
        }
        let h = host
        return !h.isEmpty && (h == site || site.hasSuffix("." + h) || h.hasSuffix("." + site))
    }

    /// Whether the cookie belongs to `domain` or one of its subdomains
    /// (dots and case ignored), as the old `cookies clear --domain` matched.
    func isIn(domain other: String) -> Bool {
        let trimmedOther = Self.trimDotsSlice(other)
        guard !trimmedOther.isEmpty else { return false }
        let dom = Self.trimLeadingDotSlice(domain)
        if Self.isAllASCII(dom) && Self.isAllASCII(trimmedOther) {
            return Self.asciiEqualsIgnoreCase(dom, trimmedOther)
                || Self.asciiHasDotSuffixIgnoreCase(dom, suffix: trimmedOther)
        }
        let h = host
        let o = String(decoding: trimmedOther, as: UTF8.self).lowercased()
        return !o.isEmpty && (h == o || h.hasSuffix("." + o))
    }

    private static func trimLeadingDotSlice(_ text: String) -> Substring.UTF8View {
        let utf8 = text.utf8
        if let first = utf8.first, first == 0x2E {
            return text[text.index(after: text.startIndex)...].utf8
        }
        return text[...].utf8
    }

    private static func trimDotsSlice(_ text: String) -> Substring.UTF8View {
        let utf8 = text.utf8
        var start = utf8.startIndex
        let end = utf8.endIndex
        while start < end && utf8[start] == 0x2E { utf8.formIndex(after: &start) }
        var stop = end
        while stop > start {
            let prev = utf8.index(before: stop)
            if utf8[prev] == 0x2E {
                stop = prev
            } else {
                break
            }
        }
        return text[start..<stop].utf8
    }

    private static func isAllASCII(_ slice: Substring.UTF8View) -> Bool {
        for byte in slice where byte >= 0x80 { return false }
        return true
    }

    private static func isAllASCII(_ view: String.UTF8View) -> Bool {
        for byte in view where byte >= 0x80 { return false }
        return true
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func asciiEqualsLowercase(_ text: String, _ expectedLower: String) -> Bool {
        let a = text.utf8
        let b = expectedLower.utf8
        guard a.count == b.count else { return false }
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex {
            let ba = a[i]
            if ba >= 0x80 { return text.lowercased() == expectedLower }
            if asciiLower(ba) != b[j] { return false }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func asciiEqualsIgnoreCase(_ a: Substring.UTF8View, _ b: Substring.UTF8View) -> Bool {
        guard a.count == b.count else { return false }
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex {
            if asciiLower(a[i]) != asciiLower(b[j]) { return false }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func asciiHasDotSuffixIgnoreCase(_ text: Substring.UTF8View, suffix: Substring.UTF8View) -> Bool {
        let needed = suffix.count + 1
        guard text.count >= needed else { return false }
        var i = text.index(text.endIndex, offsetBy: -needed)
        guard text[i] == 0x2E else { return false }
        text.formIndex(after: &i)
        var j = suffix.startIndex
        while j < suffix.endIndex {
            if asciiLower(text[i]) != asciiLower(suffix[j]) { return false }
            text.formIndex(after: &i)
            suffix.formIndex(after: &j)
        }
        return true
    }

    private static func asciiLowercasedEqualsExact(_ lowerSrc: Substring.UTF8View, _ exact: String.UTF8View) -> Bool {
        guard lowerSrc.count == exact.count else { return false }
        var i = lowerSrc.startIndex
        var j = exact.startIndex
        while i < lowerSrc.endIndex {
            if asciiLower(lowerSrc[i]) != exact[j] { return false }
            lowerSrc.formIndex(after: &i)
            exact.formIndex(after: &j)
        }
        return true
    }

    private static func asciiExactHasDotLowercasedSuffix(_ exact: String.UTF8View, suffix: Substring.UTF8View) -> Bool {
        let needed = suffix.count + 1
        guard exact.count >= needed else { return false }
        var i = exact.index(exact.endIndex, offsetBy: -needed)
        guard exact[i] == 0x2E else { return false }
        exact.formIndex(after: &i)
        var j = suffix.startIndex
        while j < suffix.endIndex {
            if exact[i] != asciiLower(suffix[j]) { return false }
            exact.formIndex(after: &i)
            suffix.formIndex(after: &j)
        }
        return true
    }

    private static func asciiLowercasedHasDotExactSuffix(_ lowerSrc: Substring.UTF8View, suffix: String.UTF8View) -> Bool {
        let needed = suffix.count + 1
        guard lowerSrc.count >= needed else { return false }
        var i = lowerSrc.index(lowerSrc.endIndex, offsetBy: -needed)
        guard lowerSrc[i] == 0x2E else { return false }
        lowerSrc.formIndex(after: &i)
        var j = suffix.startIndex
        while j < suffix.endIndex {
            if asciiLower(lowerSrc[i]) != suffix[j] { return false }
            lowerSrc.formIndex(after: &i)
            suffix.formIndex(after: &j)
        }
        return true
    }

    private static func matchesCookieHost(requestHost: String, cookieDomain: String, hostOnly: Bool) -> Bool {
        let reqSlice = requestHost[...].utf8
        let domSlice = trimLeadingDotSlice(cookieDomain)
        if isAllASCII(reqSlice) && isAllASCII(domSlice) {
            if asciiEqualsIgnoreCase(reqSlice, domSlice) { return true }
            return !hostOnly && asciiHasDotSuffixIgnoreCase(reqSlice, suffix: domSlice)
        }
        let reqLower = requestHost.lowercased()
        let hostLower = (cookieDomain.hasPrefix(".") ? String(cookieDomain.dropFirst()) : cookieDomain).lowercased()
        return reqLower == hostLower || (!hostOnly && reqLower.hasSuffix("." + hostLower))
    }

    private static func matchesCookiePath(requestPath: String, cookiePath: String) -> Bool {
        let r = requestPath.utf8
        let p = cookiePath.utf8
        if isAllASCII(r) && isAllASCII(p) {
            guard r.count >= p.count else { return false }
            var i = r.startIndex
            var j = p.startIndex
            while j < p.endIndex {
                if r[i] != p[j] { return false }
                r.formIndex(after: &i)
                p.formIndex(after: &j)
            }
            if i == r.endIndex { return true }
            if let last = p.last, last == 0x2F { return true }
            return r[i] == 0x2F
        }
        return requestPath == cookiePath || (requestPath.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || requestPath.dropFirst(cookiePath.count).hasPrefix("/")))
    }
}

/// What `BrowserPageOperation.cookies` does.
public enum BrowserPageCookieRequest: Sendable, Hashable {
    case list
    case set([BrowserPageCookie])
    /// Deletes cookies matching each one's name, domain and path.
    case delete([BrowserPageCookie])
}
