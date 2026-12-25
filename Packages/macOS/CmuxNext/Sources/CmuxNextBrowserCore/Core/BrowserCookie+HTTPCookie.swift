public import Foundation

/// Foundation cookies for a WebKit store. `HTTPCookiePropertyKey` has no
/// HttpOnly key, so an HttpOnly cookie is parsed from a `Set-Cookie`
/// header, as the old app's `BrowserCookieBuilder` did (#10530). Parsing
/// caps its expiry at 400 days from now (RFC 6265bis), as Chromium does.
nonisolated extension BrowserCookie {
    private static let dotSet = CharacterSet(charactersIn: ".")

    /// Nil when a field cannot be a cookie (or HttpOnly did not survive).
    public var httpCookie: HTTPCookie? {
        if let sameSite, !["lax", "strict", "none"].contains(sameSite) { return nil }
        guard Self.isHeaderSafe(name), Self.isHeaderSafe(value), Self.isHeaderSafe(domain), Self.isHeaderSafe(path) else { return nil }
        let host = domain.trimmingCharacters(in: Self.dotSet)
        guard !host.isEmpty, let url = URL(string: (secure ? "https://" : "http://") + host + "/") else { return nil }
        guard httpOnly else {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path, .originURL: url]
            if secure { properties[.secure] = "TRUE" }
            if let expires { properties[.expires] = expires }
            if let sameSite { properties[.sameSitePolicy] = sameSite }
            return HTTPCookie(properties: properties)
        }
        var header = "\(name)=\(value); Path=\(path)"
        if domain.hasPrefix(".") { header += "; Domain=\(domain)" }
        if secure { header += "; Secure" }
        if let expires { header += "; Expires=" + Self.httpDate(expires) }
        if let sameSite { header += "; SameSite=\(sameSite)" }
        header += "; HttpOnly"
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
        guard parsed.count == 1, let cookie = parsed.first, cookie.isHTTPOnly, cookie.name == name, cookie.value == value,
              cookie.path == path, cookie.isSecure == secure else { return nil }
        return cookie
    }

    /// No `;`, CR, LF or other control characters, which would end or split the header.
    public static func isHeaderSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0.value == 0x3B || $0.value < 0x20 || $0.value == 0x7F }
    }

    private static let makeHTTPDateFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"; return f
    }

    /// An RFC 1123 date (cached per thread since DateFormatter is not Sendable).
    package static func httpDate(_ date: Date) -> String {
        let dict = Thread.current.threadDictionary, key = "cmux.BrowserCookie.httpDate"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeHTTPDateFormatter(); dict[key] = f; return f }()
        return formatter.string(from: date)
    }
}
