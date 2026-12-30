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

    private static func trimLeadingDotSlice(_ text: String) -> String.UTF8View.SubSequence {
        let utf8 = text.utf8
        if utf8.first == 0x2E { return utf8.dropFirst() }
        return utf8.dropFirst(0)
    }

    private static func trimDotsSlice(_ text: String) -> String.UTF8View.SubSequence {
        var slice = text.utf8.dropFirst(0)
        while slice.first == 0x2E { slice = slice.dropFirst() }
        while slice.last == 0x2E { slice = slice.dropLast() }
        return slice
    }

    private static func isAllASCII<S: Sequence>(_ seq: S) -> Bool where S.Element == UInt8 {
        for byte in seq where byte >= 0x80 { return false }
        return true
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func asciiEqualsLowercase(_ text: String, _ expectedLower: String) -> Bool {
        let a = text.utf8
        let b = expectedLower.utf8
        guard a.count == b.count else { return false }
        for (ba, bb) in zip(a, b) {
            if ba >= 0x80 { return text.lowercased() == expectedLower }
            if asciiLower(ba) != bb { return false }
        }
        return true
    }

    private static func asciiEqualsIgnoreCase(_ a: String.UTF8View.SubSequence, _ b: String.UTF8View.SubSequence) -> Bool {
        guard a.count == b.count else { return false }
        for (ba, bb) in zip(a, b) {
            if asciiLower(ba) != asciiLower(bb) { return false }
        }
        return true
    }

    private static func asciiHasDotSuffixIgnoreCase(_ text: String.UTF8View.SubSequence, suffix: String.UTF8View.SubSequence) -> Bool {
        let needed = suffix.count + 1
        guard text.count >= needed else { return false }
        let tail = text.suffix(needed)
        guard tail.first == 0x2E else { return false }
        for (bt, bs) in zip(tail.dropFirst(), suffix) {
            if asciiLower(bt) != asciiLower(bs) { return false }
        }
        return true
    }

    private static func asciiLowercasedEqualsExact(_ lowerSrc: String.UTF8View.SubSequence, _ exact: String.UTF8View) -> Bool {
        guard lowerSrc.count == exact.count else { return false }
        for (ba, bb) in zip(lowerSrc, exact) {
            if asciiLower(ba) != bb { return false }
        }
        return true
    }

    private static func asciiExactHasDotLowercasedSuffix(_ exact: String.UTF8View, suffix: String.UTF8View.SubSequence) -> Bool {
        let needed = suffix.count + 1
        guard exact.count >= needed else { return false }
        let tail = exact.suffix(needed)
        guard tail.first == 0x2E else { return false }
        for (bt, bs) in zip(tail.dropFirst(), suffix) {
            if bt != asciiLower(bs) { return false }
        }
        return true
    }

    private static func asciiLowercasedHasDotExactSuffix(_ lowerSrc: String.UTF8View.SubSequence, suffix: String.UTF8View) -> Bool {
        let needed = suffix.count + 1
        guard lowerSrc.count >= needed else { return false }
        let tail = lowerSrc.suffix(needed)
        guard tail.first == 0x2E else { return false }
        for (bt, bs) in zip(tail.dropFirst(), suffix) {
            if asciiLower(bt) != bs { return false }
        }
        return true
    }

    private static func matchesCookieHost(requestHost: String, cookieDomain: String, hostOnly: Bool) -> Bool {
        let reqSlice = requestHost.utf8.dropFirst(0)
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
            var rIt = r.makeIterator()
            for pb in p {
                guard let rb = rIt.next(), rb == pb else { return false }
            }
            guard let nextByte = rIt.next() else { return true }
            if p.last == 0x2F { return true }
            return nextByte == 0x2F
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
