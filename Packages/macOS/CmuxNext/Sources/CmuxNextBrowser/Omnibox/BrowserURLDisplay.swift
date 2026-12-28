public import Foundation

/// How the address bar shows a URL.
public nonisolated enum BrowserURLDisplay {
    /// Compact text shown when the field is not being edited: no `https://`,
    /// no `www.`, no trailing slash on a bare host, percent escapes decoded.
    /// `http://` is kept so insecure pages stay recognizable; `chrome://`
    /// and `chrome-extension://` are kept as Chromium keeps them. A file
    /// shows its path, `~/…` under `home` (the user's home folder; tests
    /// pass their own), as a shell and the Markdown tab's mock show it.
    /// Fast single-pass formatter for ordinary ASCII `http`/`https` URLs, avoiding `URLComponents`.
    package static func fastHTTPDisplayAndHost(_ url: URL) -> (display: String, lowerHost: String)? {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        return raw.utf8.withContiguousStorageIfAvailable { buf -> (String, String)? in
            let n = buf.count
            guard n > 7 else { return nil }
            @inline(__always) func lo(_ b: UInt8) -> UInt8 { (b &- 0x41) < 26 ? (b | 0x20) : b }
            guard lo(buf[0]) == 0x68, lo(buf[1]) == 0x74, lo(buf[2]) == 0x74, lo(buf[3]) == 0x70 else { return nil }
            let isHTTP: Bool
            let schemeEnd: Int
            if buf[4] == 0x3A && buf[5] == 0x2F && buf[6] == 0x2F {
                isHTTP = true; schemeEnd = 7
            } else if n > 8 && lo(buf[4]) == 0x73 && buf[5] == 0x3A && buf[6] == 0x2F && buf[7] == 0x2F {
                isHTTP = false; schemeEnd = 8
            } else { return nil }
            var authEnd = schemeEnd, colon = -1, port = 0, labels = 0, inLabel = false
            while authEnd < n {
                let b = buf[authEnd]
                if b == 0x2F || b == 0x3F || b == 0x23 { break }
                if colon >= 0 {
                    guard (b &- 0x30) < 10 else { return nil }
                    if authEnd == colon + 1 && b == 0x30 { return nil }
                    port = port * 10 + Int(b &- 0x30)
                    guard port <= 65_535 else { return nil }
                } else if b == 0x3A {
                    colon = authEnd
                } else {
                    guard (b &- 0x61) < 26 || (b &- 0x41) < 26 || (b &- 0x30) < 10 || b == 0x2D || b == 0x2E || b == 0x5F else {
                        return nil
                    }
                    if b == 0x2E { inLabel = false } else if !inLabel { inLabel = true; labels += 1 }
                }
                authEnd += 1
            }
            let hostEnd = colon >= 0 ? colon : authEnd
            guard hostEnd > schemeEnd, colon < 0 || colon + 1 < authEnd else { return nil }
            for i in authEnd..<n {
                let b = buf[i]
                if b <= 0x20 || b >= 0x7F || b == 0x22 || b == 0x25 || b == 0x3C || b == 0x3E
                    || b == 0x5C || b == 0x5E || b == 0x60 || b == 0x7B || b == 0x7C || b == 0x7D { return nil }
            }
            let startsWWW = hostEnd - schemeEnd >= 4 && lo(buf[schemeEnd]) == 0x77
                && lo(buf[schemeEnd + 1]) == 0x77 && lo(buf[schemeEnd + 2]) == 0x77 && buf[schemeEnd + 3] == 0x2E
            let dispStart = (startsWWW && labels > 2) ? schemeEnd + 4 : schemeEnd
            let dispEnd = (n - authEnd == 1 && buf[authEnd] == 0x2F) ? n - 1 : n
            let dispSlice = UnsafeBufferPointer(rebasing: buf[dispStart..<dispEnd])
            let display: String
            if isHTTP {
                let len = 7 + dispSlice.count
                display = String(unsafeUninitializedCapacity: len) { out in
                    out[0] = 0x68; out[1] = 0x74; out[2] = 0x74; out[3] = 0x70
                    out[4] = 0x3A; out[5] = 0x2F; out[6] = 0x2F
                    for j in 0..<dispSlice.count { out[7 + j] = dispSlice[j] }
                    return len
                }
            } else {
                display = String(decoding: dispSlice, as: UTF8.self)
            }
            let lhStart = startsWWW ? schemeEnd + 4 : schemeEnd
            var hasUpper = false
            for i in lhStart..<hostEnd where (buf[i] &- 0x41) < 26 { hasUpper = true; break }
            let lowerHost: String
            if !hasUpper {
                lowerHost = String(decoding: UnsafeBufferPointer(rebasing: buf[lhStart..<hostEnd]), as: UTF8.self)
            } else {
                let len = hostEnd - lhStart
                lowerHost = String(unsafeUninitializedCapacity: len) { out in
                    for j in 0..<len { out[j] = lo(buf[lhStart + j]) }
                    return len
                }
            }
            return (display, lowerHost)
        } ?? nil
    }

    public static func displayText(for url: URL?, home: String = NSHomeDirectory()) -> String {
        guard let url else { return "" }
        if let fast = fastHTTPDisplayAndHost(url) { return fast.display }
        if let demo = onboardingDemoDisplayURL(for: url) { return demo }
        if BrowserNewTabPage.isNewTabPage(url) || isRemoteDesktopPage(url) { return "" }
        if url.isFileURL { return tildePath(url.path(percentEncoded: false), home: home) }

        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty else {
            return url.absoluteString
        }
        let scheme = components.scheme?.lowercased()
        components.scheme = nil
        components.user = nil
        components.password = nil
        if host.lowercased().hasPrefix("www."), host.split(separator: ".").count > 2 {
            components.host = String(host.dropFirst(4))
        }
        var text = components.string ?? url.absoluteString
        if text.hasPrefix("//") { text.removeFirst(2) }
        if components.path == "/", components.query == nil, components.fragment == nil {
            text.removeLast()
        }
        text = text.removingPercentEncoding ?? text
        // Chromium's own pages keep their scheme, as Chromium shows them
        // (`chrome://extensions`, never a bare `extensions`).
        if let scheme, scheme == "http" || ChromiumInternalURL.chromiumSchemes.contains(scheme) {
            return scheme + "://" + text
        }
        return text
    }

    /// What the address bar shows at rest: a web page's host alone (no scheme, no `www.`, no path, query or fragment;
    /// a port stays, so `localhost:3000` is still told apart), as Safari shows it. A page that is not on the web
    /// (a file, `chrome://`, a blank page) shows ``displayText(for:home:)``. The page's security shows in the chip
    /// beside it, so `http://` is dropped too.
    public static func restingText(for url: URL?, home: String = NSHomeDirectory()) -> String {
        guard let url else { return "" }
        if let fast = fastHTTPRestingText(url) { return fast }
        guard let scheme = url.scheme,
              BrowserUTF8FastPaths.equalsLowerASCII(scheme, "https") || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "http"),
              var host = url.host(percentEncoded: false), !host.isEmpty else {
            return displayText(for: url, home: home)
        }
        if host.lowercased().hasPrefix("www."), host.split(separator: ".").count > 2 { host = String(host.dropFirst(4)) }
        if host.contains(":") { host = "[\(host)]" }
        guard let port = url.port else { return host }
        return "\(host):\(port)"
    }

    /// Single-pass ASCII `http`/`https` resting-host extractor avoiding `URL.scheme`, `URL.host`, `URL.port`.
    private static func fastHTTPRestingText(_ url: URL) -> String? {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        return raw.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            guard n > 7 else { return nil }
            let schemeEnd: Int
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "http://") {
                schemeEnd = 7
            } else if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "https://") {
                schemeEnd = 8
            } else { return nil }
            var authEnd = schemeEnd, colon = -1, port = 0, labels = 0, inLabel = false
            while authEnd < n {
                let b = buf[authEnd]
                if b == 0x2F || b == 0x3F || b == 0x23 { break }
                if colon >= 0 {
                    guard BrowserUTF8FastPaths.isDigit(b) else { return nil }
                    if authEnd == colon + 1 && b == 0x30 { return nil }
                    port = port * 10 + Int(b &- 0x30)
                    guard port <= 65_535 else { return nil }
                } else if b == 0x3A {
                    colon = authEnd
                } else {
                    guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2D || b == 0x2E || b == 0x5F else { return nil }
                    if b == 0x2E { inLabel = false } else if !inLabel { inLabel = true; labels += 1 }
                }
                authEnd += 1
            }
            let hostEnd = colon >= 0 ? colon : authEnd
            guard hostEnd > schemeEnd, colon < 0 || colon + 1 < authEnd else { return nil }
            let startsWWW = hostEnd - schemeEnd >= 4
                && BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: schemeEnd, end: hostEnd, "www.")
            let start = (startsWWW && labels > 2) ? schemeEnd + 4 : schemeEnd
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<authEnd]), as: UTF8.self)
        } ?? nil
    }

    /// `path` with `home` (and only home, never a sibling such as
    /// `/Users/me2`) replaced by `~`.
    static func tildePath(_ path: String, home: String) -> String {
        let fast: String? = path.utf8.withContiguousStorageIfAvailable { pBuf -> String? in
            home.utf8.withContiguousStorageIfAvailable { hBuf -> String? in
                var hLen = hBuf.count
                while hLen > 1 && hBuf[hLen - 1] == 0x2F { hLen -= 1 }
                guard hLen > 1 else { return path }
                var pTrim = pBuf.count
                while pTrim > 1 && pBuf[pTrim - 1] == 0x2F { pTrim -= 1 }
                if pTrim == hLen {
                    var eq = true
                    for i in 0..<hLen where pBuf[i] != hBuf[i] { eq = false; break }
                    if eq { return "~" }
                }
                guard pBuf.count > hLen && pBuf[hLen] == 0x2F else { return path }
                for i in 0..<hLen where pBuf[i] != hBuf[i] { return path }
                let tailLen = pBuf.count - hLen
                return String(unsafeUninitializedCapacity: 1 + tailLen) { out in
                    out[0] = 0x7E // '~'
                    for i in 0..<tailLen { out[1 + i] = pBuf[hLen + i] }
                    return 1 + tailLen
                }
            }
        } ?? nil
        if let fast { return fast }
        var home = home
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        guard home.count > 1 else { return path }
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed == home { return "~" }
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// The host's UTF-16 range inside `displayText(for:)`, which the
    /// omnibar draws at full strength while the rest of the URL is dimmed
    /// (Chromium's host emphasis). Nil for file URLs and blank pages. `text`
    /// is the compact text or the full URL (`browser.omnibar.showFullURLs`).
    public static func hostRange(in text: String, for url: URL?) -> NSRange? {
        guard let url else { return nil }
        if let demo = onboardingDemoDisplayURL(for: url) {
            let host = demo.split(separator: "/", maxSplits: 1).first.map(String.init) ?? demo
            if text.lowercased().hasPrefix(host.lowercased()) {
                return NSRange(location: 0, length: host.utf16.count)
            }
            return nil
        }
        if let fast = fastASCIIHostRange(in: text, for: url) { return fast }
        guard !url.isFileURL, let fullHost = url.host(percentEncoded: false), !fullHost.isEmpty else { return nil }
        var host = fullHost
        if host.lowercased().hasPrefix("www."), host.split(separator: ".").count > 2 { host = String(host.dropFirst(4)) }
        let scheme = url.scheme?.lowercased() ?? ""
        let prefix = !scheme.isEmpty && text.lowercased().hasPrefix(scheme + "://") ? scheme + "://" : ""
        let rest = text.dropFirst(prefix.count).lowercased()
        for candidate in [host, fullHost] {
            let hostText = candidate.contains(":") && !candidate.hasPrefix("[") ? "[\(candidate)]" : candidate
            if rest.hasPrefix(hostText.lowercased()) { return NSRange(location: prefix.utf16.count, length: hostText.utf16.count) }
        }
        return nil
    }

    /// Zero-alloc ASCII UTF-8 fast path for `hostRange(in:for:)`.
    private static func fastASCIIHostRange(in text: String, for url: URL) -> NSRange?? {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        return text.utf8.withContiguousStorageIfAvailable { tBuf -> NSRange?? in
            guard BrowserUTF8FastPaths.isSafeASCII(tBuf) else { return nil }
            return raw.utf8.withContiguousStorageIfAvailable { uBuf -> NSRange?? in
                guard BrowserUTF8FastPaths.isSafeASCII(uBuf) else { return nil }
                let uLen = uBuf.count
                let sep = BrowserUTF8FastPaths.indexOfSchemeSeparator(uBuf)
                guard sep > 0 else { return nil }
                if BrowserUTF8FastPaths.equalsLowerASCII(uBuf, start: 0, end: sep, "file") { return .some(nil) }
                let hostStart = sep + 3
                var authEnd = hostStart, colon = -1, labels = 0, inLabel = false
                while authEnd < uLen {
                    let b = uBuf[authEnd]
                    if b == 0x2F || b == 0x3F || b == 0x23 { break }
                    if b == 0x40 || b == 0x5B || b == 0x25 { return nil }
                    if colon < 0 {
                        if b == 0x3A { colon = authEnd }
                        else {
                            guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2D || b == 0x2E || b == 0x5F else { return nil }
                            if b == 0x2E { inLabel = false } else if !inLabel { inLabel = true; labels += 1 }
                        }
                    }
                    authEnd += 1
                }
                let hostEnd = colon >= 0 ? colon : authEnd
                guard hostEnd > hostStart else { return .some(nil) }
                let prefixLen: Int
                if tBuf.count >= hostStart
                    && BrowserUTF8FastPaths.equalsCI(tBuf, 0, sep, uBuf, 0, sep)
                    && tBuf[sep] == 0x3A && tBuf[sep + 1] == 0x2F && tBuf[sep + 2] == 0x2F {
                    prefixLen = hostStart
                } else {
                    prefixLen = 0
                }
                let startsWWW = hostEnd - hostStart >= 4
                    && BrowserUTF8FastPaths.hasPrefixLowerASCII(uBuf, start: hostStart, end: hostEnd, "www.")
                let shortStart = (startsWWW && labels > 2) ? hostStart + 4 : hostStart
                let shortLen = hostEnd - shortStart
                if tBuf.count - prefixLen >= shortLen,
                   BrowserUTF8FastPaths.equalsCI(tBuf, prefixLen, prefixLen + shortLen, uBuf, shortStart, hostEnd) {
                    return .some(NSRange(location: prefixLen, length: shortLen))
                }
                if shortStart != hostStart {
                    let fullLen = hostEnd - hostStart
                    if tBuf.count - prefixLen >= fullLen,
                       BrowserUTF8FastPaths.equalsCI(tBuf, prefixLen, prefixLen + fullLen, uBuf, hostStart, hostEnd) {
                        return .some(NSRange(location: prefixLen, length: fullLen))
                    }
                }
                return .some(nil)
            } ?? nil
        } ?? nil
    }

    /// Full text placed in the field when editing starts.
    public static func editingText(for url: URL?) -> String {
        guard let url, !BrowserNewTabPage.isNewTabPage(url), !isRemoteDesktopPage(url) else { return "" }
        if let demo = onboardingDemoDisplayURL(for: url) { return demo }
        return url.absoluteString
    }

    /// Clean display URL for self-contained static onboarding `data:text/html` preview pages
    /// tagged with `;cmux-demo=<display>` (in the MIME parameter list, preserved by both WebKit
    /// and Chromium) or `#cmux-demo=<display>` so no local HTTP server or Vite process is needed.
    public static func onboardingDemoDisplayURL(for url: URL) -> String? {
        let raw = url.absoluteString
        let isData = raw.utf8.withContiguousStorageIfAvailable { buf in
            BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: buf.count, "data:")
        } ?? (url.scheme?.lowercased() == "data")
        guard isData else { return nil }
        if let comma = raw.firstIndex(of: ",") {
            let header = raw[..<comma]
            for param in header.split(separator: ";") where param.hasPrefix("cmux-demo=") {
                let rawValue = String(param.dropFirst("cmux-demo=".count))
                let decoded = rawValue.removingPercentEncoding ?? rawValue
                if !decoded.isEmpty { return decoded }
            }
        }
        if let fragment = url.fragment, fragment.hasPrefix("cmux-demo=") {
            let rawValue = String(fragment.dropFirst("cmux-demo=".count))
            let decoded = rawValue.removingPercentEncoding ?? rawValue
            if !decoded.isEmpty { return decoded }
        }
        // WebKit percent-encodes `#` to `%23` on `data:` URLs.
        if let range = raw.range(of: "%23cmux-demo=", options: .backwards) {
            let rawValue = String(raw[range.upperBound...])
            let decoded = rawValue.removingPercentEncoding ?? rawValue
            if !decoded.isEmpty { return decoded }
        }
        return nil
    }

    /// A remote desktop tab (`cmux://remote-view?…`, the native Swift pane): its address is the
    /// tab's saved record, not a page, so the field stays empty (the tab title names the machine)
    /// and typing an address there opens that page instead.
    static func isRemoteDesktopPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme, BrowserUTF8FastPaths.equalsLowerASCII(scheme, "cmux"),
              let host = url.host(percentEncoded: false) else { return false }
        return BrowserUTF8FastPaths.equalsLowerASCII(host, "remote-view")
    }

    /// Title for tab strips and window titles: the page title, else the host,
    /// else nil (callers show their own "New Tab").
    public static func title(for state: BrowserTabState) -> String? {
        if let title = state.title { return title }
        guard let url = state.url, !BrowserNewTabPage.isNewTabPage(url) else { return nil }
        return url.host() ?? url.lastPathComponent
    }
}
