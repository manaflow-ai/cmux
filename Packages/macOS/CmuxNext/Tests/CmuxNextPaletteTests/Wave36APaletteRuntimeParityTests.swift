import Foundation
import Testing
@testable import CmuxNextPalette

@Suite("Wave 36A Palette pure Swift runtime parity")
struct Wave36APaletteRuntimeParityTests {
    private static func refWeb(_ token: String) -> PaletteQueryTarget? {
        let lower = token.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: token), let host = url.host(), !host.isEmpty else { return nil }
            return .web(url)
        }
        guard !token.contains("://"), !token.hasPrefix("/"), !token.hasPrefix("~"), !token.hasPrefix(".") else { return nil }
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
            guard PaletteQueryTargetParser.commonTLDs.contains(tld) || hasMore || hasPort else { return nil }
            scheme = "https"
        }
        guard let url = URL(string: "\(scheme)://\(token)"), url.host() != nil else { return nil }
        return .web(url)
    }

    @Test("PaletteQueryTargetParser.web parity across domains, IPs, localhost, and plain words")
    func queryTargetParserParity() {
        let parser = PaletteQueryTargetParser(home: "/Users/test", kind: { _ in nil })
        var tokens = [
            "", "a", "settings", "new", "reload", "localhost", "localhost:3000", "LOCALHOST/api",
            "localhost:999999", "localhost:", "localhost:abc",
            "http://example.com", "HTTPS://GitHub.com/manaflow-ai/cmux", "http://", "ftp://example.com",
            "/Users/alice", "~/Projects", "./foo.com", ".hidden.com",
            "127.0.0.1", "10.0.0.2:8080/health", "256.0.0.1", "1.2.3", "1.2.3.4.5",
            "github.com", "GITHUB.COM/a/b?x=1#y", "foo.md", "foo.md/readme", "foo.md:8080",
            "-bad.com", "bad-.com", "a..b.com", "a_b.com", "sub.domain-1.example.dev",
            "café.com", "münchen.de/path", "ex.12", "a.b",
            String(repeating: "a", count: 63) + ".com",
            String(repeating: "a", count: 64) + ".com",
        ]
        for tld in PaletteQueryTargetParser.commonTLDs.sorted() {
            tokens.append("site.\(tld)")
            tokens.append("SITE.\(tld.uppercased())")
        }
        for token in tokens {
            #expect(parser.web(token) == Self.refWeb(token), "web mismatch for \(token)")
        }
    }

    @Test("FrecencyStore normalizedQuery, pickPrefixes, and strongestKeys parity")
    func frecencyParity() {
        let queries = [
            "", "   ", "\t\n\r ", "a", "new tab", "  New   Tab\t\nNow  ",
            "a b c d e f g", "1234567890", "   Hello   World   ",
            "Café  Au\u{00A0}Lait", "日本語  テスト  クエリ",
        ]
        for q in queries {
            let expectedNorm = q.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            #expect(FrecencyStore.normalizedQuery(q) == expectedNorm, "normalizedQuery mismatch for \(q.debugDescription)")
            #expect(PaletteRankerBridgeFrecency.normalized(q) == expectedNorm)

            let chars = Array(expectedNorm)
            var seen = Set<String>()
            let expectedPrefixes = (0..<min(chars.count, FrecencyStore.pickPrefixCharacters)).compactMap { last -> String? in
                var p = String(chars[...last])
                while p.last == " " { p.removeLast() }
                return !p.isEmpty && seen.insert(p).inserted ? p : nil
            }
            #expect(FrecencyStore.pickPrefixes(q) == expectedPrefixes, "pickPrefixes mismatch for \(q.debugDescription)")
        }

        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var entries: [String: FrecencyStore.Entry] = [:]
        for i in 0..<40 {
            entries["cmd.\(i)"] = FrecencyStore.Entry(score: Double(i % 7) + 1.0, lastUsed: now.addingTimeInterval(-Double(i * 3600)))
        }
        let store = FrecencyStore(entries: entries)
        let actual = store.strongestKeys(8, now: now)
        let refScored = entries.compactMap { k, e -> (String, Double)? in
            let s = e.score * pow(2, -max(0, now.timeIntervalSince(e.lastUsed)) / store.halfLife)
            return s >= 0.05 ? (k, s) : nil
        }.sorted { $0.1 > $1.1 }
        let cutoff = refScored[7].1
        let expectedKeys = Set(refScored.prefix { $0.1 >= cutoff }.map(\.0))
        #expect(Set(actual) == expectedKeys)
    }

    @Test("TabSearchPlan rows, lastPathComponentFast, and emptyQuerySelection parity")
    func tabSearchPlanParity() {
        let paths = ["", "/", "///", "/Users/alice/Projects/cmux", "/Users/alice/docs/", "relative.swift", "/Users/café/日本語/"]
        for p in paths {
            let ns = (p as NSString).lastPathComponent
            #expect(TabSearchPlan.lastPathComponentFast(p) == ns, "lastPathComponent mismatch for \(p)")
        }

        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        var entries: [TabSearchEntry] = []
        for i in 0..<80 {
            let isClosed = i >= 20
            let state: TabSearchEntry.State = isClosed
                ? .closed(closedAt: now.addingTimeInterval(-Double(i * 60)))
                : .open(isCurrent: i == 3, lastActive: now.addingTimeInterval(-Double(i * 10)))
            entries.append(TabSearchEntry(
                id: "tab-\(i)", kind: i % 2 == 0 ? .terminal : .browser, title: "Tab \(i)",
                url: i % 2 == 1 ? "https://example.com/\(i)" : nil,
                cwd: i % 2 == 0 ? "/Users/alice/Projects/repo-\(i)/" : nil,
                process: i % 2 == 0 ? "zsh" : nil,
                workspaceID: "ws-\(i % 4)", workspaceTitle: "Workspace \(i % 4)",
                windowTitle: "Window \(i % 2)", machine: nil, order: i, state: state
            ))
        }
        entries.append(entries[0])

        let fmt = TabSearchPlan.makeRelativeFormatter()
        for style in [TabSearchStyle.recent, .compact, .grouped] {
            let rows = TabSearchPlan.rows(entries, style: style, now: now, relativeFormatter: fmt)
            #expect(rows.count == 20 + TabSearchPlan.closedSearchable)
            if style != .grouped {
                #expect(rows[0].entry.isCurrent == true)
                #expect(rows[0].rankBias == TabSearchPlan.recencyBoost)
                #expect(TabSearchPlan.emptyQuerySelection(rows) == 1)
            }
        }
        let closedOnly = TabSearchPlan.rows(Array(entries[20..<30]), style: .recent, now: now, relativeFormatter: fmt)
        #expect(TabSearchPlan.emptyQuerySelection(closedOnly) == 0)
    }

    @Test("PaletteScopeToken.matches ASCII fast path matches Foundation diacritic/case-insensitive range")
    func scopeTokenMatchesParity() {
        let needles = ["", "cmux", "CMUX", "Term", "café", "cafe", "a\r\nb", "repo-1", "XYZ"]
        let haystacks = [
            ("", nil),
            ("Cmux Terminal", "Workspace /Users/alice/repo-1"),
            ("Café Notes", "résumé draft"),
            ("line1\r\nline2", "a\r\nb"),
            ("UPPERCASE SESSION", "lowercase subtitle"),
        ]
        for needle in needles {
            for kind in PaletteScopeToken.Kind.allCases {
                let token = PaletteScopeToken(kind: kind, text: needle)
                let matcher = PaletteScopeToken.PreparedMatcher(token)
                for (title, subtitle) in haystacks {
                    let field = kind == .session ? title : (subtitle ?? "")
                    let expected = field.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    #expect(token.matches(title: title, subtitle: subtitle) == expected, "token.matches mismatch")
                    #expect(matcher.matches(title: title, subtitle: subtitle) == expected, "matcher.matches mismatch")
                }
            }
        }
    }
}
