@testable import CmuxNextBrowser
import Foundation
import Testing

/// Chrome's URLBlocklist / URLAllowlist filter format, with the examples of
/// Chrome's admin help (support.google.com/chrome/a/answer/9942583).
@Suite struct BrowserURLFilterTests {
    static func blocks(_ blocklist: [String], _ allowlist: [String], _ url: String) -> Bool {
        BrowserURLFilter(blocklist: blocklist, allowlist: allowlist).blocks(URL(string: url)!)
    }

    static func blocks(_ blocklist: [String], _ url: String) -> Bool {
        blocks(blocklist, [], url)
    }

    @Test func hostMatchesItselfAndSubdomains() {
        #expect(Self.blocks(["example.com"], "https://example.com"))
        #expect(Self.blocks(["example.com"], "http://mail.example.com/inbox"))
        #expect(Self.blocks(["example.com"], "https://EXAMPLE.com./"))
        #expect(!Self.blocks(["example.com"], "https://notexample.com"))
        #expect(!Self.blocks(["example.com"], "https://example.com.evil.org"))
    }

    @Test func leadingDotMatchesOnlyTheHost() {
        #expect(Self.blocks([".example.com"], "https://example.com/a"))
        #expect(!Self.blocks([".example.com"], "https://mail.example.com"))
    }

    @Test func schemePortPathAndQuery() {
        #expect(Self.blocks(["https://*"], "https://a.org"))
        #expect(!Self.blocks(["https://*"], "http://a.org"))
        #expect(Self.blocks(["example.com/path"], "https://example.com/path/more"))
        #expect(!Self.blocks(["example.com/path"], "https://example.com/other"))
        #expect(Self.blocks(["example.com:8080"], "http://example.com:8080/"))
        #expect(!Self.blocks(["example.com:8080"], "http://example.com/"))
        #expect(Self.blocks(["youtube.com/watch?v=V1"], "https://www.youtube.com/watch?v=V1&t=3"))
        #expect(!Self.blocks(["youtube.com/watch?v=V1"], "https://www.youtube.com/watch?v=V2"))
        #expect(Self.blocks(["file://*"], "file:///Users/me/secret.txt"))
        #expect(Self.blocks(["192.168.1.1"], "http://192.168.1.1/admin"))
    }

    /// Block everything except an allowlist: the classic kiosk policy.
    @Test func allowlistIsTheExceptionAndTheMoreSpecificFilterWins() {
        #expect(!Self.blocks(["*"], ["example.com"], "https://docs.example.com/a"))
        #expect(Self.blocks(["*"], ["example.com"], "https://other.org"))
        #expect(Self.blocks(["example.com/private"], ["example.com"], "https://example.com/private/x"))
        #expect(!Self.blocks(["example.com/private"], ["example.com"], "https://example.com/public"))
        #expect(!Self.blocks(["example.com"], ["example.com"], "https://example.com"))  // a tie: allowed
        #expect(!Self.blocks(["example.org/private"], ["example.org/private/handbook"], "https://example.org/private/handbook/1"))
    }

    @Test func cmuxPagesAndBlankAreNeverBlocked() {
        #expect(!Self.blocks(["*"], "about:blank"))
        #expect(!Self.blocks(["*"], "cmux-page://cmux/newtab"))
    }

    @Test func unreadableFiltersAreIgnored() {
        #expect(BrowserURLFilter(blocklist: ["*.example.com", "", "  "], allowlist: []).isEmpty)
        #expect(BrowserURLFilter.none.isEmpty)
        #expect(!Self.blocks([], "https://example.com"))
    }
}

@Suite struct BrowserURLFilterRuleParityTests {
    private static func referenceIsIPAddress(_ host: String) -> Bool {
        if host.hasPrefix("[") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    private static func referenceParse(_ raw: String) -> BrowserURLFilterRule? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text == "*" {
            return BrowserURLFilterRule(scheme: nil, host: "", matchesSubdomains: true, port: nil, path: "", query: [])
        }
        var scheme: String?
        if let range = text.range(of: "://") {
            scheme = text[..<range.lowerBound].lowercased()
            text = String(text[range.upperBound...])
            if scheme == "*" { scheme = nil }
        }
        var query: [String] = []
        if let mark = text.firstIndex(of: "?") {
            query = text[text.index(after: mark)...].split(separator: "&").map(String.init).filter { !$0.isEmpty }
            text = String(text[..<mark])
        }
        var path = ""
        if let slash = text.firstIndex(of: "/") {
            path = String(text[slash...])
            text = String(text[..<slash])
        }
        if path == "/" || path == "/*" { path = "" }
        if path.hasSuffix("*") { path.removeLast() }
        var host = text.lowercased()
        var port: Int?
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]"), let number = Int(host[host.index(after: colon)...]) {
            port = number
            host = String(host[..<colon])
        } else if host.hasSuffix(":*") {
            host.removeLast(2)
        }
        var subdomains = true
        if host.hasPrefix(".") {
            subdomains = false
            host.removeFirst()
        }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "*" { host = "" }
        if referenceIsIPAddress(host) { subdomains = false }
        guard !host.contains("*") else { return nil }
        guard !host.isEmpty || scheme != nil || !path.isEmpty || raw.contains("*") else { return nil }
        return BrowserURLFilterRule(scheme: scheme, host: host, matchesSubdomains: subdomains, port: port, path: path, query: query)
    }

    private static func referenceMatches(_ rule: BrowserURLFilterRule, _ url: URL) -> Bool {
        let urlScheme = url.scheme?.lowercased() ?? ""
        if let scheme = rule.scheme, scheme != urlScheme { return false }
        if !rule.host.isEmpty {
            var urlHost = (url.host(percentEncoded: false) ?? "").lowercased()
            while urlHost.hasSuffix(".") { urlHost.removeLast() }
            if urlHost.hasPrefix("[") && urlHost.hasSuffix("]") { urlHost = String(urlHost.dropFirst().dropLast()) }
            let bare = rule.host.hasPrefix("[") && rule.host.hasSuffix("]") ? String(rule.host.dropFirst().dropLast()) : rule.host
            guard urlHost == bare || (rule.matchesSubdomains && urlHost.hasSuffix("." + bare)) else { return false }
        }
        if let port = rule.port, port != (url.port ?? BrowserURLFilterRule.defaultPort(urlScheme)) { return false }
        if !rule.path.isEmpty {
            let urlPath = url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)
            guard urlPath.hasPrefix(rule.path) else { return false }
        }
        if !rule.query.isEmpty {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems ?? []
            for wanted in rule.query {
                let parts = wanted.split(separator: "=", maxSplits: 1).map(String.init)
                let name = parts[0]
                let value = parts.count > 1 ? parts[1] : nil
                guard items.contains(where: { $0.name == name && (value == nil || $0.value == value) }) else { return false }
            }
        }
        return true
    }

    @Test func isIPAddressMatchesReference() {
        let hosts = [
            "", "127.0.0.1", "0.0.0.0", "255.255.255.255", "256.0.0.1", "1.2.3", "1.2.3.4.5",
            "+1.2.3.4", "001.002.003.004", "1.2.3.-1", "1.2.3.a", "[::1]", "[2001:db8::1]",
            "example.com", "1.2..4", "1.2.3.", ".1.2.3",
        ]
        for host in hosts {
            #expect(BrowserURLFilterRule.isIPAddress(host) == Self.referenceIsIPAddress(host), "host=\(host)")
        }
    }

    @Test func parseAndMatchParityAcrossPatternsAndURLs() {
        let patterns = [
            "", "   ", "*", " * ", "https://*", "HTTP://Example.COM:80/Path/*?a=1&b&&c=",
            ".example.com", "example.com...", "example.com:*", "example.com:443/a/b?k=v&flag",
            "[::1]:8080/api", "127.0.0.1/admin", "file://*", "*://example.com/x?a==b",
            "bad*host.com", "ws://socket.example.com:80/live", "wss://socket.example.com:443/live",
            "ftp://files.example.com:21/pub", "example.com/?v=1&x=2", "example.com/",
            "example.com/*", "\u{00A0}https://example.com\u{00A0}",
        ]
        let urls = [
            "https://example.com",
            "HTTPS://Sub.Example.COM./a/b/c?k=v&flag=1",
            "http://example.com/Path/sub?a=1&b=2&c=",
            "http://example.com:80/Path/sub?a=1&b&c=9",
            "https://example.com/x?a==b",
            "https://example.com/x?a=%3Db",
            "http://[::1]:8080/api/v1",
            "http://127.0.0.1/admin/panel",
            "http://sub.127.0.0.1/admin",
            "ws://socket.example.com/live",
            "wss://socket.example.com/live",
            "ftp://files.example.com/pub/readme",
            "https://www.example.com/?v=1&x=2&extra=3",
            "https://www.example.com/?",
            "file:///tmp/test.txt",
        ].compactMap(URL.init(string:))

        for pattern in patterns {
            let actual = BrowserURLFilterRule(pattern: pattern)
            let expected = Self.referenceParse(pattern)
            #expect(actual == expected, "pattern=\(pattern)")
            if let rule = actual {
                for url in urls {
                    #expect(rule.matches(url) == Self.referenceMatches(rule, url), "pattern=\(pattern) url=\(url)")
                }
            }
        }
    }
}
