public import Foundation

/// Foundation cookies for a WebKit store. `HTTPCookiePropertyKey` has no
/// HttpOnly key, so an HttpOnly cookie is parsed from a `Set-Cookie`
/// header, as the old app's `BrowserCookieBuilder` did (#10530). Parsing
/// caps its expiry at 400 days from now (RFC 6265bis), as Chromium does.
nonisolated extension BrowserCookie {
    /// Nil when a field cannot be a cookie (or HttpOnly did not survive).
    public var httpCookie: HTTPCookie? {
        if let sameSite, sameSite != "lax", sameSite != "strict", sameSite != "none" { return nil }
        guard Self.isHeaderSafe(name), Self.isHeaderSafe(value), Self.isHeaderSafe(domain), Self.isHeaderSafe(path) else { return nil }
        let host = Self.trimmingDots(domain)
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
    /// Single-byte UTF-8 check: 0x00..<0x20, 0x3B, and 0x7F never appear in multi-byte UTF-8 sequences.
    public static func isHeaderSafe(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            for i in 0..<buf.count {
                let b = buf[i]
                if b == 0x3B || b < 0x20 || b == 0x7F { return false }
            }
            return true
        }) {
            return result
        }
        for b in text.utf8 {
            if b == 0x3B || b < 0x20 || b == 0x7F { return false }
        }
        return true
    }

    private static func trimmingDots(_ text: String) -> Substring {
        let utf8 = text.utf8
        var start = utf8.startIndex
        let endIndex = utf8.endIndex
        while start < endIndex, utf8[start] == 0x2E {
            utf8.formIndex(after: &start)
        }
        var end = endIndex
        while end > start {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2E { break }
            end = prev
        }
        return text[start..<end]
    }

    private static let makeHTTPDateFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"; return f
    }

    /// An RFC 1123 date (zero-alloc civil-time UTC fast path with DateFormatter fallback).
    package static func httpDate(_ date: Date) -> String {
        if let formatted = BrowserCivilTime.formatRFC1123UTC(date) {
            return formatted
        }
        return httpDateSlowPath(date)
    }

    /// Reference `DateFormatter` path used as fallback outside 1583...9999 and for parity tests.
    package static func httpDateSlowPath(_ date: Date) -> String {
        let dict = Thread.current.threadDictionary, key = "cmux.BrowserCookie.httpDate"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeHTTPDateFormatter(); dict[key] = f; return f }()
        return formatter.string(from: date)
    }
}
