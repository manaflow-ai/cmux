@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Foundation
import Testing

/// Parity and speed assertions for the omnibox quick index (`recent`, short-prefix `search`, incremental `upsert`)
/// and address-prefix emphasis binary search.
nonisolated struct OmniboxQuickIndexSpeedTests {
    @Test func recentMatchesBruteForceSortAcrossTiesAndUpdates() throws {
        let now = OmniboxFixtures.now
        var rows = OmniboxFixtures.rows(400, seed: 42)
        // Add explicit tie cases on lastVisit and visitCount.
        let tiedTime = now.addingTimeInterval(-30)
        rows.append(OmniboxHistoryRow(url: try #require(URL(string: "https://beta.example/tie")), title: "Beta Tie",
                                      visitCount: 5, typedCount: 1, lastVisit: tiedTime))
        rows.append(OmniboxHistoryRow(url: try #require(URL(string: "https://alpha.example/tie")), title: "Alpha Tie",
                                      visitCount: 5, typedCount: 1, lastVisit: tiedTime))
        rows.append(OmniboxHistoryRow(url: try #require(URL(string: "https://gamma.example/tie")), title: "Gamma Tie",
                                      visitCount: 9, typedCount: 1, lastVisit: tiedTime))

        var index = OmniboxQuickIndex()
        index.reset(rows, now: now)
        let actual = index.recent(now: now, limit: 10)
        let expected = index.rows.sorted { lhs, rhs in
            if lhs.lastVisit != rhs.lastVisit { return lhs.lastVisit > rhs.lastVisit }
            if lhs.visitCount != rhs.visitCount { return lhs.visitCount > rhs.visitCount }
            return lhs.url.absoluteString < rhs.url.absoluteString
        }.prefix(10)
        #expect(actual.map(\.row.url) == expected.map(\.url))
        #expect(actual[0].row.url.absoluteString == "https://gamma.example/tie")
        #expect(actual[1].row.url.absoluteString == "https://alpha.example/tie")
        #expect(actual[2].row.url.absoluteString == "https://beta.example/tie")
    }

    @Test func incrementalUpsertsKeepSearchAndShortListsInExactParityWithFullRebuild() throws {
        let now = OmniboxFixtures.now
        let baseRows = OmniboxFixtures.rows(300, seed: 99)
        var incremental = OmniboxQuickIndex()
        incremental.reset(baseRows, now: now)

        // 1. Timestamp-only update (same words, same fixed score -> O(1) path)
        var row0 = baseRows[0]
        row0.lastVisit = now.addingTimeInterval(-5)
        incremental.upsert(row0, now: now)

        // 2. Visit count bump (same words, higher fixed score -> shortLists-only update path)
        var row1 = baseRows[1]
        row1.visitCount += 20
        row1.typedCount += 2
        incremental.upsert(row1, now: now)

        // 3. Title change (changed words -> full word + shortLists update path)
        var row2 = baseRows[2]
        row2.title = "Quantum Omnibar Benchmark Guide"
        incremental.upsert(row2, now: now)

        // 4. Removal
        incremental.remove(baseRows[3].url)

        // Compare against a fresh full rebuild of the exact same rows.
        var rebuilt = OmniboxQuickIndex()
        rebuilt.reset(incremental.rows, now: now)

        let probes = ["a", "g", "gi", "git", "qua", "quantum", "quantum guide", "zzznomatch", "a zzznomatch"]
        for query in probes {
            let lhs = incremental.search(query, now: now, limit: 8)
            let rhs = rebuilt.search(query, now: now, limit: 8)
            #expect(lhs == rhs, "mismatch for query \"\(query)\"")
        }
        #expect(incremental.recent(now: now, limit: 8) == rebuilt.recent(now: now, limit: 8))
    }

    @Test func recentAndIncrementalUpsertsStayFastOverTwentyThousandRows() {
        let now = OmniboxFixtures.now
        let rows = OmniboxFixtures.rows(OmniboxQuickIndex.defaultCap, seed: 2026)
        var history = OmniboxQuickIndex()
        history.reset(rows, now: now)
        let clock = ContinuousClock()

        // Warmup + fastest of 5 passes for zero-prefix recent lookup over 20,000 rows.
        _ = history.recent(now: now, limit: 8)
        let recentBest = (0..<5).map { _ in
            clock.measure { _ = history.recent(now: now, limit: 8) }
        }.min() ?? .zero

        // Incremental repeat-visit upserts (same words, timestamp bump) over 20,000 rows.
        var sample = rows[0]
        let upsertElapsed = clock.measure {
            for step in 1...50 {
                sample.lastVisit = now.addingTimeInterval(Double(step))
                history.upsert(sample, now: now)
            }
        }
        let optimized = !_isDebugAssertConfiguration()
        #expect(recentBest < .milliseconds(optimized ? 4 : 15), "recent(20k) took \(recentBest)")
        #expect(upsertElapsed < .milliseconds(optimized ? 5 : 25), "50 repeat upserts over 20k took \(upsertElapsed)")
    }

    @Test func addressPrefixEmphasisMatchesLinearPrefixSearch() {
        let cases: [(input: String, text: String, expected: [NSRange])] = [
            ("https://github.com/manaflow-ai/cmux/pull/85293", "github.com", [NSRange(location: 0, length: 10)]),
            ("https://www.github.com/manaflow-ai/cmux/pull/85293", "github.com", [NSRange(location: 0, length: 10)]),
            ("https://github.com/manaflow-ai/cmux/pull/85293", "Omnibar: the bar icon shows site icon", []),
            ("http://docs.swift.org/swift-book/documentation", "docs.swift.org", [NSRange(location: 0, length: 14)]),
            ("a.b/c", "a.b", [NSRange(location: 0, length: 3)]),
            ("a.academy/path", "xa.a.academy", [NSRange(location: 3, length: 9)]),
            ("ab/c", "ab", []),
        ]
        for item in cases {
            let actual = OmniboxEmphasis.matches(of: item.input, in: item.text, addressPrefixes: true)
            #expect(actual == item.expected, "input=\(item.input) text=\(item.text)")
        }
    }

    @Test func fastURLDisplayMatchesURLComponentsAcrossEdgeCases() throws {
        let cases: [(String, String)] = [
            ("https://example.com/", "example.com"),
            ("https://www.example.com/", "example.com"),
            ("https://www.com/", "www.com"),
            ("https://WWW.GitHub.COM/Manaflow-AI/cmux", "GitHub.COM/Manaflow-AI/cmux"),
            ("http://www.example.com/a?b=1#c", "http://example.com/a?b=1#c"),
            ("HTTP://EXAMPLE.COM/", "http://EXAMPLE.COM"),
            ("https://example.com:8080/", "example.com:8080"),
            ("https://example.com:080/", "example.com:80"),
            ("https://example.com/?q=1", "example.com/?q=1"),
            ("https://example.com/#frag", "example.com/#frag"),
            ("https://user:pass@example.com/a", "example.com/a"),
            ("https://example.com/a%20b", "example.com/a b"),
            ("https://[::1]:8080/x", "[::1]:8080/x"),
            ("chrome://extensions/", "chrome://extensions"),
            ("https://www..com/", "www..com"),
            ("http://localhost:3000/", "http://localhost:3000"),
            ("https://example.com", "example.com"),
        ]
        for (raw, expected) in cases {
            let url = try #require(URL(string: raw))
            #expect(BrowserURLDisplay.displayText(for: url) == expected, "raw=\(raw)")
            if let fast = BrowserURLDisplay.fastHTTPDisplayAndHost(url) {
                var refHost = url.host(percentEncoded: false)?.lowercased() ?? ""
                if refHost.hasPrefix("www.") { refHost.removeFirst(4) }
                #expect(fast.lowerHost == refHost, "host raw=\(raw)")
            }
        }
        let base = try #require(URL(string: "https://example.com/dir/"))
        let relative = try #require(URL(string: "sub/page", relativeTo: base))
        #expect(BrowserURLDisplay.fastHTTPDisplayAndHost(relative) == nil)
    }

    @Test func asciiFastPathsMatchUnicodeAndReferenceOracle() {
        let samples = ["", "  GitHub.com/foo ", "https://www.GitHub.com/a", "HTTP://www.foo.bar",
                       "日本語 テスト", "café e\u{0301}", "a\r\nb", "1 2 3 4 5 6 7 8 9 10"]
        for sample in samples {
            #expect(OmniboxText.firstWord(sample) == OmniboxText.words(sample).first, "sample=\(sample)")
        }
        #expect(OmniboxQuickScore.match(tokens: ["e"], spaced: [" e"], host: "e\u{0301}.example",
                                        url: "e\u{0301}.example", titleSpaced: " e\u{0301}") == nil)
        #expect(OmniboxCalculator.evaluate("github") == nil)
        #expect(OmniboxCalculator.evaluate("12345") == nil)
        #expect(OmniboxCalculator.evaluate("2 + 3 * 4") == 14)
        #expect(OmniboxCalculator.evaluate("10 × 5") == 50)
        #expect(OmniboxCalculator.evaluate("10 ÷ 2") == 5)
        #expect(OmniboxInternalPages.typedName("cloud") == nil)
        #expect(OmniboxInternalPages.typedName("api") == nil)
        #expect(OmniboxInternalPages.typedName("  CHROME://settings") == "settings")
        #expect(OmniboxInternalPages.typedName("about:blank") == "blank")

        let rows = OmniboxFixtures.rows(600, seed: 2026)
        var index = OmniboxQuickIndex()
        index.reset(rows, now: OmniboxFixtures.now)
        let queries = OmniboxFixtures.queries(150, from: rows, seed: 77)
        for query in queries {
            let actual = index.search(query, now: OmniboxFixtures.now, limit: 8)
            let expected = OmniboxFixtures.reference(rows, query, limit: 8)
            #expect(actual == expected, "oracle mismatch for query=\(query)")
        }
    }
}
