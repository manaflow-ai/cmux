public import Foundation

/// Reads a palette query as a path or a web address.
///
/// A path is absolute (`/…`), home-relative (`~`, `~/…`), or relative to
/// the focused pane's folder (`./…`, `../…`, `a/b`, or a bare name with a
/// dot such as `README.md`); it must exist. A web address has an `http` or
/// `https` scheme, or is a bare host (`github.com/x`, `localhost:3000`,
/// `10.0.0.2:8080`). A path that exists wins over a host reading. Words
/// after the first space are the trailing text, unless the whole query is
/// itself an existing path (paths with spaces).
///
/// File system access goes through `kind`, so tests pass a fake.
public struct PaletteQueryTargetParser: Sendable {
    /// What is at a path: a file, a folder, or nothing.
    public enum Kind: Sendable { case file, folder }

    public var home: String
    public var kind: @Sendable (String) -> Kind?

    public init(home: String = NSHomeDirectory(), kind: @escaping @Sendable (String) -> Kind? = PaletteQueryTargetParser.diskKind) {
        self.home = home
        self.kind = kind
    }

    /// The real file system.
    public static let diskKind: @Sendable (String) -> Kind? = { path in
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .folder : .file
    }

    /// Hosts typed without a scheme or a path still read as web addresses
    /// for these endings (`example.com`); any other ending needs a path or a
    /// port (`foo.md` is a file name, `foo.md/x` a page).
    static let commonTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "ai", "app", "co", "sh", "so", "gg", "me", "tv", "xyz", "edu", "gov",
        "us", "uk", "de", "fr", "jp", "cn", "ca", "au", "in", "ru", "br", "nl", "eu", "info", "tech", "cloud", "site",
    ]

    /// The place `query` names, with any words after it; nil when it names none.
    /// `base` is the focused pane's folder, for relative paths.
    public func parse(_ query: String, base: String?) -> PaletteQueryMatch? {
        let text = GlobalSearchText.trimWhitespacesAndNewlines(query)
        guard !text.isEmpty else { return nil }
        // A path with spaces: the whole query, when it exists.
        if text.utf8.contains(0x20), let target = path(text, base: base) { return PaletteQueryMatch(target: target) }
        let head: String
        let rest: String?
        if let space = text.firstIndex(where: \.isWhitespace) {
            head = String(text[..<space])
            let tail = GlobalSearchText.trimWhitespacesAndNewlines(String(text[space...]))
            rest = tail.isEmpty ? nil : tail
        } else {
            head = text
            rest = nil
        }
        if let target = path(head, base: base) ?? web(head) { return PaletteQueryMatch(target: target, trailingText: rest) }
        return nil
    }

    /// An existing file or folder at `token`, read as a path.
    func path(_ token: String, base: String?) -> PaletteQueryTarget? {
        var raw = token
        if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL { raw = url.path }
        let absolute: String
        if raw == "~" || raw.hasPrefix("~/") {
            absolute = home + raw.dropFirst(1)
        } else if raw.hasPrefix("/") {
            absolute = raw
        } else {
            // Relative: only path-like text, so a plain search word never becomes a path.
            let pathLike = raw.hasPrefix("./") || raw.hasPrefix("../") || raw == "." || raw == ".." || raw.contains("/") || raw.contains(".")
            guard pathLike, let base, base.hasPrefix("/") else { return nil }
            absolute = (base as NSString).appendingPathComponent(raw)
        }
        let standardized = (absolute as NSString).standardizingPath
        guard let found = kind(standardized) else { return nil }
        let url = URL(fileURLWithPath: standardized, isDirectory: found == .folder)
        return found == .folder ? .folder(url) : .file(url)
    }

    @inline(__always)
    private static func isCommonASCIITLD(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 2 && len <= 5 else { return false }
        var key: UInt64 = 0
        for i in start..<end {
            key = (key << 8) | UInt64(GlobalSearchText.lowerASCII(buf[i]))
        }
        switch key {
        case 0x636F6D, 0x6F7267, 0x6E6574, 0x696F, 0x646576, 0x6169, 0x617070, 0x636F, // com org net io dev ai app co
             0x7368, 0x736F, 0x6767, 0x6D65, 0x7476, 0x78797A, 0x656475, 0x676F76,     // sh so gg me tv xyz edu gov
             0x7573, 0x756B, 0x6465, 0x6672, 0x6A70, 0x636E, 0x6361, 0x6175,           // us uk de fr jp cn ca au
             0x696E, 0x7275, 0x6272, 0x6E6C, 0x6575, 0x696E666F, 0x74656368,           // in ru br nl eu info tech
             0x636C6F7564, 0x73697465:                                                  // cloud site
            return true
        default:
            return false
        }
    }

    /// A web address at `token`.
    func web(_ token: String) -> PaletteQueryTarget? {
        enum Classification {
            case explicitHTTP
            case scheme(String)
            case reject
            case fallbackUnicode
        }
        var copy = token
        let classified: Classification = copy.withUTF8 { buf in
            let count = buf.count
            guard count >= 4 else { return .reject }
            let b0 = buf[0]
            if b0 == 0x2F || b0 == 0x7E || b0 == 0x2E { return .reject } // '/', '~', '.'
            // Check http:// or https:// prefix case-insensitively without allocating.
            if (b0 == 0x68 || b0 == 0x48) && count >= 7
                && (buf[1] == 0x74 || buf[1] == 0x54)
                && (buf[2] == 0x74 || buf[2] == 0x54)
                && (buf[3] == 0x70 || buf[3] == 0x50) {
                if buf[4] == 0x3A && buf[5] == 0x2F && buf[6] == 0x2F { return .explicitHTTP }
                if count >= 8 && (buf[4] == 0x73 || buf[4] == 0x53)
                    && buf[5] == 0x3A && buf[6] == 0x2F && buf[7] == 0x2F { return .explicitHTTP }
            }
            // Reject any other "://" anywhere in token.
            if count >= 3 {
                var s = 0
                while s + 2 < count {
                    if buf[s] == 0x3A && buf[s + 1] == 0x2F && buf[s + 2] == 0x2F { return .reject }
                    s += 1
                }
            }
            var hostPartEnd = 0
            var lastColon = -1
            var hasDot = false
            while hostPartEnd < count {
                let b = buf[hostPartEnd]
                if b == 0x2F || b == 0x3F || b == 0x23 { break } // '/', '?', '#'
                if b >= 0x80 { return .fallbackUnicode }
                if b == 0x3A { lastColon = hostPartEnd }
                else if b == 0x2E { hasDot = true }
                hostPartEnd += 1
            }
            let hasMore = hostPartEnd < count
            var hostEnd = hostPartEnd
            var hasPort = false
            if lastColon >= 0 {
                let portStart = lastColon + 1
                let portLen = hostPartEnd - portStart
                guard portLen >= 1 && portLen <= 5 else { return .reject }
                for i in portStart..<hostPartEnd {
                    let b = buf[i]
                    guard b >= 0x30 && b <= 0x39 else { return .reject }
                }
                hostEnd = lastColon
                hasPort = true
            }
            // Fast reject plain words (no '.', not 'localhost').
            if !hasDot {
                if hostEnd == 9,
                   GlobalSearchText.lowerASCII(buf[0]) == 0x6C, GlobalSearchText.lowerASCII(buf[1]) == 0x6F,
                   GlobalSearchText.lowerASCII(buf[2]) == 0x63, GlobalSearchText.lowerASCII(buf[3]) == 0x61,
                   GlobalSearchText.lowerASCII(buf[4]) == 0x6C, GlobalSearchText.lowerASCII(buf[5]) == 0x68,
                   GlobalSearchText.lowerASCII(buf[6]) == 0x6F, GlobalSearchText.lowerASCII(buf[7]) == 0x73,
                   GlobalSearchText.lowerASCII(buf[8]) == 0x74 {
                    return (hasPort || hasMore) ? .scheme("http") : .reject
                }
                return .reject
            }
            // Validate dot-separated labels in one pass (IPv4 + hostname + TLD).
            var labelCount = 0
            var isIPv4 = true
            var validLabels = true
            var lastLabelStart = 0
            var lastLabelEnd = 0
            var segStart = 0
            var idx = 0
            while idx <= hostEnd {
                if idx == hostEnd || buf[idx] == 0x2E {
                    let segLen = idx - segStart
                    labelCount += 1
                    lastLabelStart = segStart
                    lastLabelEnd = idx
                    if segLen == 0 || segLen > 63 || buf[segStart] == 0x2D || buf[idx - 1] == 0x2D {
                        validLabels = false
                    }
                    var segAllDigits = segLen >= 1 && segLen <= 3
                    var octet = 0
                    for k in segStart..<idx {
                        let b = buf[k]
                        let isDigit = b >= 0x30 && b <= 0x39
                        let isAlpha = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                        if isDigit {
                            octet = octet * 10 + Int(b - 0x30)
                        } else {
                            segAllDigits = false
                            if !isAlpha && b != 0x2D { validLabels = false }
                        }
                    }
                    if !segAllDigits || octet > 255 { isIPv4 = false }
                    segStart = idx + 1
                }
                idx += 1
            }
            if labelCount == 4 && isIPv4 { return .scheme("http") }
            guard labelCount >= 2, validLabels else { return .reject }
            let tldLen = lastLabelEnd - lastLabelStart
            guard tldLen >= 2 else { return .reject }
            for k in lastLabelStart..<lastLabelEnd {
                let b = buf[k]
                guard (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) else { return .reject }
            }
            guard hasMore || hasPort || Self.isCommonASCIITLD(buf, start: lastLabelStart, end: lastLabelEnd) else { return .reject }
            return .scheme("https")
        }
        switch classified {
        case .reject:
            return nil
        case .explicitHTTP:
            guard let url = URL(string: token), let host = url.host(), !host.isEmpty else { return nil }
            return .web(url)
        case .scheme(let scheme):
            guard let url = URL(string: "\(scheme)://\(token)"), url.host() != nil else { return nil }
            return .web(url)
        case .fallbackUnicode:
            let hostPart = String(token.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
            let hasMore = hostPart.count < token.count
            var host = hostPart
            var hasPort = false
            if let colon = hostPart.lastIndex(of: ":") {
                let port = hostPart[hostPart.index(after: colon)...]
                guard !port.isEmpty, port.allSatisfy(\.isNumber), port.count <= 5 else { return nil }
                host = String(hostPart[..<colon])
                hasPort = true
            }
            let local = host.lowercased() == "localhost"
            let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let isIPv4 = labels.count == 4 && labels.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) && (Int($0) ?? 256) <= 255 }
            let validLabels = labels.allSatisfy { label in
                !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                    && label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
            }
            let scheme: String
            if local || isIPv4 {
                guard local ? (hasPort || hasMore) : true else { return nil }
                scheme = "http"
            } else {
                guard labels.count >= 2, validLabels, let tld = labels.last?.lowercased(), tld.count >= 2, tld.allSatisfy(\.isLetter) else { return nil }
                guard Self.commonTLDs.contains(tld) || hasMore || hasPort else { return nil }
                scheme = "https"
            }
            guard let url = URL(string: "\(scheme)://\(token)"), url.host() != nil else { return nil }
            return .web(url)
        }
    }
}
