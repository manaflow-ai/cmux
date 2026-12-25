import Foundation

nonisolated extension HistoryQueryText {
    /// Fast-path URL displayability check for `.page` and `.location` entries, with per-query directory cache.
    static func isDisplayable(_ entry: HistoryEntry, dirCache: inout [String: Bool]) -> Bool {
        switch entry.payload {
        case .page(let text, _):
            return isDisplayablePageURL(text, dirCache: &dirCache)
        case .location(let location, _):
            guard location.title != "~" else { return false }
            guard let url = location.url else { return true }
            return isDisplayableLocationURL(url, dirCache: &dirCache)
        case .closed, .command, .agent:
            return true
        }
    }

    private static func isDisplayablePageURL(_ text: String, dirCache: inout [String: Bool]) -> Bool {
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            guard n >= 5 else { return false }
            if let afterScheme = httpSchemeBodyStart(buf) {
                if isSimpleSafeHTTPBody(buf, from: afterScheme) { return true }
                return nil
            }
            if hasExplicitNonWebOrFileScheme(buf) { return false }
            return nil
        } ?? nil
        if let fast { return fast }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "file" else { return false }
        if url.isFileURL {
            return !HistoryQuery.isDirectoryPath(url.path, cache: &dirCache)
        }
        return true
    }

    private static func isDisplayableLocationURL(_ url: String, dirCache: inout [String: Bool]) -> Bool {
        // For `.location`, any URL starting with `http:` or `https:` (case-insensitive) can never be
        // `cmux:`, `about:blank`, or `file:`, and if `URL(string:)` returns nil the original code also accepts it.
        let fastTrue = url.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            guard n >= 5 else { return false }
            if asciiLower(buf[0]) == 0x68 && asciiLower(buf[1]) == 0x74
                && asciiLower(buf[2]) == 0x74 && asciiLower(buf[3]) == 0x70 {
                if buf[4] == 0x3A { return true }
                if n >= 6 && asciiLower(buf[4]) == 0x73 && buf[5] == 0x3A { return true }
            }
            return false
        } ?? false
        if fastTrue { return true }
        if let parsed = URL(string: url) {
            if parsed.scheme?.lowercased() == "cmux" || parsed.absoluteString.lowercased() == "about:blank" {
                return false
            }
            if parsed.isFileURL, HistoryQuery.isDirectoryPath(parsed.path, cache: &dirCache) {
                return false
            }
        }
        return true
    }


    @inline(__always)
    private static func httpSchemeBodyStart(_ buf: UnsafeBufferPointer<UInt8>) -> Int? {
        let n = buf.count
        guard n >= 7,
              asciiLower(buf[0]) == 0x68, asciiLower(buf[1]) == 0x74,
              asciiLower(buf[2]) == 0x74, asciiLower(buf[3]) == 0x70 else { return nil }
        if buf[4] == 0x3A && buf[5] == 0x2F && buf[6] == 0x2F { return 7 }
        if n >= 8 && asciiLower(buf[4]) == 0x73 && buf[5] == 0x3A && buf[6] == 0x2F && buf[7] == 0x2F { return 8 }
        return nil
    }

    /// Conservative check that `buf[start...]` is a guaranteed-valid `URL(string:)` HTTP(S) authority + path/query/fragment.
    private static func isSimpleSafeHTTPBody(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Bool {
        let n = buf.count
        guard start < n else { return false }
        var i = start
        guard isASCIIAlphaNum(buf[i]) else { return false }
        i &+= 1
        while i < n {
            let b = buf[i]
            if isASCIIAlphaNum(b) || b == 0x2D || b == 0x2E {
                i &+= 1
            } else {
                break
            }
        }
        if i < n && buf[i] == 0x3A {
            i &+= 1
            let portStart = i
            while i < n && buf[i] >= 0x30 && buf[i] <= 0x39 { i &+= 1 }
            let portLen = i &- portStart
            guard portLen >= 1 && portLen <= 5 else { return false }
        }
        guard i == n || buf[i] == 0x2F || buf[i] == 0x3F || buf[i] == 0x23 else { return false }
        var sawHash = false
        while i < n {
            let b = buf[i]
            if b == 0x23 {
                if sawHash { return false }
                sawHash = true
                i &+= 1
                continue
            }
            if !isSafeRFC3986PathByte(b) { return false }
            i &+= 1
        }
        return true
    }

    private static func hasExplicitNonWebOrFileScheme(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = buf.count
        guard n >= 2, isASCIIAlpha(buf[0]) else { return false }
        var i = 1
        while i < n {
            let b = buf[i]
            if b == 0x3A {
                if i == 4 {
                    if asciiLower(buf[0]) == 0x68 && asciiLower(buf[1]) == 0x74 && asciiLower(buf[2]) == 0x74 && asciiLower(buf[3]) == 0x70 { return false }
                    if asciiLower(buf[0]) == 0x66 && asciiLower(buf[1]) == 0x69 && asciiLower(buf[2]) == 0x6C && asciiLower(buf[3]) == 0x65 { return false }
                } else if i == 5 {
                    if asciiLower(buf[0]) == 0x68 && asciiLower(buf[1]) == 0x74 && asciiLower(buf[2]) == 0x74 && asciiLower(buf[3]) == 0x70 && asciiLower(buf[4]) == 0x73 { return false }
                }
                return true
            }
            if !(isASCIIAlphaNum(b) || b == 0x2B || b == 0x2D || b == 0x2E) { return false }
            i &+= 1
        }
        return false
    }

    @inline(__always)
    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        let l = b | 0x20
        return l >= 0x61 && l <= 0x7A
    }

    @inline(__always)
    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || isASCIIAlpha(b)
    }

    @inline(__always)
    private static func isSafeRFC3986PathByte(_ b: UInt8) -> Bool {
        if isASCIIAlphaNum(b) { return true }
        switch b {
        case 0x21, 0x24, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F,
             0x3A, 0x3B, 0x3D, 0x3F, 0x40, 0x5F, 0x7E:
            return true
        default:
            return false
        }
    }
}
