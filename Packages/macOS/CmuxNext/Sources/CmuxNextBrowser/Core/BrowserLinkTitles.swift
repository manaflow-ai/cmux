public import Foundation
import Observation

/// The text of the link a page's background tab came from (a Command-click), shown as that tab's title while its
/// page loads and has not named itself. Chrome shows the bare address meanwhile (Lawrence 2026-12-02: "we need to fix
/// and even improve on top of how chrome does it"). By the link's address (``key(_:)``); an entry lives a minute and
/// at most `limit` are kept. In the browser target, not the App (code-quality.md SW14).
@MainActor @Observable
public final class BrowserLinkTitles {
    static let lifetime: Duration = .seconds(60)
    static let limit = 32
    private var titles: [String: (text: String, at: ContinuousClock.Instant)] = [:]
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    public init() {}

    /// A background tab `page` opens (`intent`, a Command-click's): its link's text, read from `page` now, while the
    /// link is there. Only for a web address.
    public func noteLink(of intent: BrowserTabIntent, from page: any BrowserTab) {
        let url: URL?
        switch intent {
        case .openURL(let target, .backgroundTab): url = target
        case .adoptTab(let child, .backgroundTab): url = child.state.url
        default: url = nil
        }
        guard let url, let scheme = url.scheme,
              BrowserUTF8FastPaths.equalsLowerASCII(scheme, "http")
              || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "https") else { return }
        Task { @MainActor [weak self] in
            let text = await page.linkText(for: url)
            self?.note(text, for: url)
        }
    }

    /// Link `text` (collapsed, at most 120 characters) titles a tab of `url` while that tab loads.
    func note(_ text: String, for url: URL) {
        guard let shown = Self.shown(text) else { return }
        let now = now(), key = Self.key(url.absoluteString)
        if titles.contains(where: { now - $0.value.at >= Self.lifetime }) { titles = titles.filter { now - $0.value.at < Self.lifetime } }
        if titles[key] == nil, titles.count >= Self.limit, let oldest = titles.min(by: { $0.value.at < $1.value.at })?.key {
            titles[oldest] = nil
        }
        titles[key] = (shown, now)
    }

    /// The link text for a loading tab of `url` whose strip title `title` is still a stand-in for one (its address,
    /// its host, or `untitled`), else nil. The caller reads the page's load state, so the title goes with the load.
    public func title(for url: String?, showing title: String, untitled: String) -> String? {
        guard let url, let entry = titles[Self.key(url)], now() - entry.at < Self.lifetime,
              title == untitled || BrowserAddressTitle.isAddress(title, of: url) else { return nil }
        return entry.text
    }

    /// One key for an address an engine writes with or without the root path's slash (`https://a.com`,
    /// `https://a.com/`).
    static func key(_ url: String) -> String {
        let fast: String? = url.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            let sep = BrowserUTF8FastPaths.indexOfSchemeSeparator(buf)
            guard sep > 0 else { return nil }
            let authStart = sep + 3
            guard authStart < n else { return nil }
            var i = authStart
            while i < n {
                let b = buf[i]
                if b == 0x2F { return url } // Already has a path starting with `/`
                if b == 0x3F || b == 0x23 { break } // Query or fragment with empty path
                if b <= 0x20 || b >= 0x7F || b == 0x40 || b == 0x5B || b == 0x25 { return nil }
                i += 1
            }
            guard i > authStart else { return nil }
            // Insert `/` at index `i` (between authority and optional query/fragment).
            return String(unsafeUninitializedCapacity: n + 1) { out in
                for k in 0..<i { out[k] = buf[k] }
                out[i] = 0x2F
                for k in i..<n { out[k + 1] = buf[k] }
                return n + 1
            }
        } ?? nil
        if let fast { return fast }
        guard var parts = URLComponents(string: url), parts.path.isEmpty, parts.host != nil else { return url }
        parts.path = "/"
        return parts.string ?? url
    }

    static func shown(_ text: String) -> String? {
        let fast: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            let n = buf.count
            var outLen = 0, i = 0, needSpace = false
            while i < n {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) {
                    while i < n {
                        let wb = buf[i]
                        if wb >= 0x80 { return nil }
                        if !BrowserUTF8FastPaths.isWS(wb) { break }
                        i += 1
                    }
                    if outLen > 0 && i < n { needSpace = true }
                } else {
                    if needSpace { outLen += 1; needSpace = false }
                    while i < n {
                        let wb = buf[i]
                        if wb >= 0x80 { return nil }
                        if BrowserUTF8FastPaths.isWS(wb) { break }
                        outLen += 1; i += 1
                    }
                }
            }
            if outLen == 0 { return .some(nil) }
            let truncated = outLen > 120
            let copyLimit = truncated ? 119 : outLen
            let finalBytes = truncated ? (119 + 3) : outLen // U+2026 ellipsis is 3 UTF-8 bytes (E2 80 A6)
            let result = String(unsafeUninitializedCapacity: finalBytes) { out in
                var dst = 0, k = 0, space = false
                while k < n && dst < copyLimit {
                    if BrowserUTF8FastPaths.isWS(buf[k]) {
                        while k < n && BrowserUTF8FastPaths.isWS(buf[k]) { k += 1 }
                        if dst > 0 && k < n { space = true }
                    } else {
                        if space {
                            out[dst] = 0x20; dst += 1; space = false
                            if dst >= copyLimit { break }
                        }
                        while k < n && !BrowserUTF8FastPaths.isWS(buf[k]) && dst < copyLimit {
                            out[dst] = buf[k]; dst += 1; k += 1
                        }
                    }
                }
                if truncated {
                    out[dst] = 0xE2; out[dst + 1] = 0x80; out[dst + 2] = 0xA6
                    dst += 3
                }
                return dst
            }
            return .some(result)
        } ?? nil
        if let fast { return fast }
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 120 ? String(words.prefix(119)) + "…" : words
    }
}

/// A browser tab's title that only stands in for its page's own: what Chromium titles a page that has none (its
/// address without the scheme), its address, its host, or a blank page's address.
nonisolated enum BrowserAddressTitle {
    static func isAddress(_ title: String, of url: String?) -> Bool {
        if BrowserUTF8FastPaths.equalsLowerASCII(title, "about:blank")
            || BrowserUTF8FastPaths.equalsLowerASCII(title, "chrome://newtab/")
            || BrowserUTF8FastPaths.equalsLowerASCII(title, "chrome://newtab") {
            return true
        }
        guard let url, !title.isEmpty else { return false }
        if title == url { return true }

        let fast: Bool? = url.utf8.withContiguousStorageIfAvailable { uBuf -> Bool? in
            title.utf8.withContiguousStorageIfAvailable { tBuf -> Bool? in
                let bareStart = schemePrefixEnd(uBuf)
                let bareLen = uBuf.count - bareStart
                let tLen = tBuf.count
                // Compare `title == bare`, `title + "/" == bare`, `bare + "/" == title`.
                if tLen == bareLen && bytesEqual(tBuf, 0, uBuf, bareStart, tLen) { return true }
                if tLen + 1 == bareLen && uBuf[uBuf.count - 1] == 0x2F && bytesEqual(tBuf, 0, uBuf, bareStart, tLen) { return true }
                if bareLen + 1 == tLen && tBuf[tLen - 1] == 0x2F && bytesEqual(tBuf, 0, uBuf, bareStart, bareLen) { return true }

                // Fast ASCII host extraction for `URL(string: url)?.host() == title`.
                guard bareStart > 0, BrowserUTF8FastPaths.isPureASCII(uBuf), BrowserUTF8FastPaths.isPureASCII(tBuf) else { return nil }
                var authEnd = bareStart
                var colon = -1
                while authEnd < uBuf.count {
                    let b = uBuf[authEnd]
                    if b == 0x2F || b == 0x3F || b == 0x23 { break }
                    if b == 0x40 || b == 0x5B || b == 0x25 || b <= 0x20 { return nil }
                    if colon < 0 && b == 0x3A { colon = authEnd }
                    authEnd += 1
                }
                let hostEnd = colon >= 0 ? colon : authEnd
                guard hostEnd > bareStart else { return nil }
                let hostLen = hostEnd - bareStart
                if hostLen != tLen { return false }
                return bytesEqual(tBuf, 0, uBuf, bareStart, hostLen)
            } ?? nil
        } ?? nil
        if let fast { return fast }

        let bare = stripScheme(url)
        if title == bare || title + "/" == bare || bare + "/" == title { return true }
        return URL(string: url)?.host().map { $0 == title } ?? false
    }

    /// Length of leading `^[A-Za-z][A-Za-z0-9+.-]*://` prefix, or 0 if absent.
    @inline(__always)
    private static func schemePrefixEnd(_ buf: UnsafeBufferPointer<UInt8>) -> Int {
        let n = buf.count
        guard n >= 4, BrowserUTF8FastPaths.isAlpha(buf[0]) else { return 0 }
        var i = 1
        while i < n {
            let b = buf[i]
            if b == 0x3A {
                if i + 2 < n && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F { return i + 3 }
                return 0
            }
            guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2B || b == 0x2E || b == 0x2D else { return 0 }
            i += 1
        }
        return 0
    }

    @inline(__always)
    private static func bytesEqual(_ a: UnsafeBufferPointer<UInt8>, _ aStart: Int,
                                   _ b: UnsafeBufferPointer<UInt8>, _ bStart: Int, _ len: Int) -> Bool {
        for i in 0..<len where a[aStart + i] != b[bStart + i] { return false }
        return true
    }

    private static func stripScheme(_ url: String) -> String {
        let offset = url.utf8.withContiguousStorageIfAvailable { schemePrefixEnd($0) } ?? 0
        guard offset > 0 else { return url }
        return String(url.utf8.dropFirst(offset)) ?? url
    }
}
