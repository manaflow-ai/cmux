public import Foundation

/// Which enabled extensions of a profile can reach a page, from their
/// manifests. Interim rule until the fork blocks extensions per tab (P6):
/// an agent may not drive a page that one of them can reach, because a
/// password manager's content script or inline menu can fill a password
/// that the agent's script then reads (plans/cmux-next/passwords.md,
/// section 3.4).
///
/// Counted: `host_permissions`, `optional_host_permissions` (they may be
/// granted at runtime), `content_scripts[].matches`, and host patterns in
/// MV2 `permissions`/`optional_permissions`. Not counted: `activeTab`
/// (granted only when the person invokes the extension). Fail closed: an
/// unreadable manifest or a pattern this rule cannot parse counts as access.
/// Paths of patterns are ignored (Chrome ignores them for host permissions;
/// for content scripts this over-counts, which is the safe side). The
/// cmux-shipped uBlock Origin (exact bundled path, pinned manifest hash) does
/// not count; a copy the person installed does.
public nonisolated struct AgentExtensionAccess {
    let manifest: (String) -> [String: Any]?

    /// `manifest` reads an extension folder's parsed manifest.json.
    public init(manifest: @escaping (String) -> [String: Any]?) { self.manifest = manifest }

    /// Reads `<extension path>/manifest.json` from disk.
    public static var fromDisk: AgentExtensionAccess {
        AgentExtensionAccess { path in
            guard let data = FileManager.default.contents(atPath: (path as NSString).appendingPathComponent("manifest.json")) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// The enabled extensions that can reach `url`. A page that is not a web
    /// or file page (about:blank, none yet) has nothing to read.
    public func blockers(_ extensions: [BrowserExtensionInfo], url: URL?) -> [BrowserExtensionInfo] {
        guard let url, let scheme = url.scheme, Self.isPageScheme(scheme) else { return [] }
        return extensions.filter { info in
            // The cmux-shipped, pinned uBlock Origin is part of cmux, not a
            // third-party extension (CEFBuiltInExtensions.isTrustedBuiltIn).
            guard info.isEnabled, !CEFBuiltInExtensions.isTrustedBuiltIn(info) else { return false }
            guard let manifest = manifest(info.path) else { return true }
            return Self.patterns(manifest).contains { matches($0, url) }
        }
    }

    static let pageSchemes: Set<String> = ["http", "https", "file", "ws", "wss", "ftp"]

    @inline(__always)
    private static func isPageScheme(_ scheme: String) -> Bool {
        BrowserUTF8FastPaths.equalsLowerASCII(scheme, "http")
            || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "https")
            || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "file")
            || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "ws")
            || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "wss")
            || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "ftp")
    }

    static func patterns(_ manifest: [String: Any]) -> [String] {
        var out: [String] = []
        for key in ["host_permissions", "optional_host_permissions"] { out += manifest[key] as? [String] ?? [] }
        for script in manifest["content_scripts"] as? [[String: Any]] ?? [] { out += script["matches"] as? [String] ?? [] }
        for key in ["permissions", "optional_permissions"] {
            out += (manifest[key] as? [Any] ?? []).compactMap { $0 as? String }.filter { $0 == "<all_urls>" || $0.contains("://") }
        }
        return out
    }

    /// Chrome match pattern against a page URL (scheme and host; any path).
    public func matches(_ pattern: String, _ url: URL) -> Bool {
        let rawScheme = url.scheme ?? ""
        if pattern == "<all_urls>" { return Self.isPageScheme(rawScheme) }
        if let fast = Self.fastASCIIMatches(pattern, rawScheme: rawScheme, url: url) { return fast }

        let scheme = rawScheme.lowercased()
        guard let separator = pattern.range(of: "://") else { return true }
        let patternScheme = pattern[..<separator.lowerBound].lowercased()
        let rest = pattern[separator.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return true }
        var host = rest[..<slash].lowercased()
        switch patternScheme {
        case "*": guard ["http", "https", "ws", "wss"].contains(scheme) else { return false }
        case "http", "https", "ws", "wss", "ftp", "file": guard patternScheme == scheme else { return false }
        default: return false
        }
        if scheme == "file" { return true }
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") {
            let port = host[host.index(after: colon)...]
            host = String(host[..<colon])
            if port != "*", let wanted = Int(port), wanted != (url.port ?? Self.defaultPort(scheme)) { return false }
        }
        let pageHost = (url.host() ?? "").lowercased()
        if host == "*" { return true }
        if host.hasPrefix("*.") {
            let base = String(host.dropFirst(2))
            return pageHost == base || pageHost.hasSuffix("." + base)
        }
        if host.contains("*") { return true }
        return pageHost == host
    }

    private static func fastASCIIMatches(_ pattern: String, rawScheme: String, url: URL) -> Bool? {
        pattern.utf8.withContiguousStorageIfAvailable { pBuf -> Bool? in
            guard BrowserUTF8FastPaths.isPureASCII(pBuf) else { return nil }
            return rawScheme.utf8.withContiguousStorageIfAvailable { sBuf -> Bool? in
                guard BrowserUTF8FastPaths.isPureASCII(sBuf) else { return nil }
                let pLen = pBuf.count
                let sep = BrowserUTF8FastPaths.indexOfSchemeSeparator(pBuf)
                guard sep >= 0 else { return true }
                let hostStart = sep + 3
                var slash = -1
                for i in hostStart..<pLen where pBuf[i] == 0x2F { slash = i; break }
                guard slash >= 0 else { return true }

                let sLen = sBuf.count
                if sep == 1 && pBuf[0] == 0x2A {
                    guard BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: sLen, "http")
                        || BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: sLen, "https")
                        || BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: sLen, "ws")
                        || BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: sLen, "wss") else { return false }
                } else if BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "http")
                    || BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "https")
                    || BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "ws")
                    || BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "wss")
                    || BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "ftp")
                    || BrowserUTF8FastPaths.equalsLowerASCII(pBuf, start: 0, end: sep, "file") {
                    guard BrowserUTF8FastPaths.equalsCI(pBuf, 0, sep, sBuf, 0, sLen) else { return false }
                } else {
                    return false
                }
                if BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: sLen, "file") { return true }

                var hostEnd = slash
                if hostEnd > hostStart && pBuf[hostEnd - 1] != 0x5D {
                    var lastColon = -1
                    for i in stride(from: hostEnd - 1, through: hostStart, by: -1) where pBuf[i] == 0x3A {
                        lastColon = i; break
                    }
                    if lastColon >= 0 {
                        let portStart = lastColon + 1
                        let portEnd = hostEnd
                        hostEnd = lastColon
                        if !(portEnd - portStart == 1 && pBuf[portStart] == 0x2A),
                           let wanted = BrowserUTF8FastPaths.parseSignedASCIIDecimalInt(pBuf, start: portStart, end: portEnd) {
                            let actualPort = url.port ?? defaultPortUTF8(sBuf)
                            if wanted != actualPort { return false }
                        }
                    }
                }

                let hostLen = hostEnd - hostStart
                if hostLen == 1 && pBuf[hostStart] == 0x2A { return true }
                let rawPageHost = url.host() ?? ""
                return rawPageHost.utf8.withContiguousStorageIfAvailable { hBuf -> Bool? in
                    guard BrowserUTF8FastPaths.isPureASCII(hBuf) else { return nil }
                    let hLen = hBuf.count
                    if hostLen >= 2 && pBuf[hostStart] == 0x2A && pBuf[hostStart + 1] == 0x2E {
                        let baseStart = hostStart + 2
                        let baseLen = hostEnd - baseStart
                        if hLen == baseLen {
                            return BrowserUTF8FastPaths.equalsCI(hBuf, 0, hLen, pBuf, baseStart, hostEnd)
                        }
                        if hLen > baseLen && hBuf[hLen - baseLen - 1] == 0x2E {
                            return BrowserUTF8FastPaths.equalsCI(hBuf, hLen - baseLen, hLen, pBuf, baseStart, hostEnd)
                        }
                        return false
                    }
                    for i in hostStart..<hostEnd where pBuf[i] == 0x2A { return true }
                    return BrowserUTF8FastPaths.equalsCI(hBuf, 0, hLen, pBuf, hostStart, hostEnd)
                } ?? nil
            } ?? nil
        } ?? nil
    }

    @inline(__always)
    private static func defaultPortUTF8(_ sBuf: UnsafeBufferPointer<UInt8>) -> Int {
        let n = sBuf.count
        if BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: n, "http")
            || BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: n, "ws") { return 80 }
        if BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: n, "https")
            || BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: n, "wss") { return 443 }
        if BrowserUTF8FastPaths.equalsLowerASCII(sBuf, start: 0, end: n, "ftp") { return 21 }
        return -1
    }

    static func defaultPort(_ scheme: String) -> Int {
        switch scheme {
        case "http", "ws": 80
        case "https", "wss": 443
        case "ftp": 21
        default: -1
        }
    }
}
