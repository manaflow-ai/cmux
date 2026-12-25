@testable import CmuxNextPalette
import Foundation
import Testing

/// Exhaustive parity tests ensuring the UTF-8 / flat-buffer / streaming-JSON fast paths in
/// `GlobalSearchCorpus`, `GlobalSearchChatSource`, and `AgentTranscriptText` produce results
/// identical to Swift/Foundation Unicode and `JSONSerialization` reference semantics.
struct GlobalSearchFastPathParityTests {
    // MARK: - Reference oracles

    private static func refWords(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func refSnippet(_ line: String, words: [String], before: Int = 48, after: Int = 110) -> String {
        guard let word = words.first(where: { line.range(of: $0, options: .caseInsensitive) != nil }),
              let range = line.range(of: word, options: .caseInsensitive) else {
            return line.count > before + after ? String(line.prefix(before + after)) + "…" : line
        }
        let start = line.index(range.lowerBound, offsetBy: -before, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(range.lowerBound, offsetBy: after, limitedBy: line.endIndex) ?? line.endIndex
        return (start > line.startIndex ? "…" : "") + line[start..<end] + (end < line.endIndex ? "…" : "")
    }

    private static func refNeedle(in line: String, words: [String]) -> String {
        guard let word = words.first(where: { line.range(of: $0, options: .caseInsensitive) != nil }) ?? words.first else { return "" }
        guard let range = line.range(of: word, options: .caseInsensitive) else { return word }
        return String(line[range])
    }

    private static func refSearchLoadedHome(
        transcripts: [String: [GlobalSearchChatHit.HomeMessage]],
        names: [String: String],
        words: [String]
    ) -> [GlobalSearchChatHit] {
        guard !words.isEmpty else { return [] }
        var hits: [(date: Date, hit: GlobalSearchChatHit)] = []
        for (conversationID, items) in transcripts {
            var newestLine: String?
            var newestDate = Date.distantPast
            var count = 0
            for message in items.reversed() {
                guard !message.text.isEmpty else { continue }
                for rawLine in message.text.split(whereSeparator: \.isNewline) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    guard !line.isEmpty else { continue }
                    let lowered = line.lowercased()
                    if words.allSatisfy({ lowered.contains($0) }) {
                        if newestLine == nil {
                            newestLine = line
                            newestDate = message.createdAt
                        }
                        count += 1
                    }
                }
            }
            if let line = newestLine {
                let hit = GlobalSearchChatHit(
                    id: "globalSearch.home.\(conversationID)", line: line,
                    title: names[conversationID] ?? GlobalSearchChatSource.homeFallbackTitle, harness: nil, host: nil,
                    matches: count, isAnswer: true, sessionID: nil, agentSessionID: nil,
                    target: .homeConversation(id: conversationID)
                )
                hits.append((newestDate, hit))
            }
        }
        return hits.sorted { $0.date > $1.date }.map(\.hit)
    }

    private static func refParseTranscript(data: Data, harness: String) -> [String] {
        var lines: [String] = []
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) where line.count <= AgentTranscriptText.maxLineBytes {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            for text in harness == "codex" ? AgentTranscriptText.codexTexts(object) : AgentTranscriptText.claudeTexts(object) {
                for row in text.split(whereSeparator: \.isNewline) {
                    let trimmed = row.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { lines.append(trimmed) }
                }
            }
        }
        return lines.count > AgentTranscriptText.maxLines ? Array(lines.suffix(AgentTranscriptText.maxLines)) : lines
    }

    // MARK: - Tests

    @Test func asciiHelpersMatchFoundationAcrossAll128Bytes() {
        for byte: UInt8 in 0..<128 {
            let ch = String(UnicodeScalar(byte))
            let padded = "\(ch)abc\(ch)"
            #expect(GlobalSearchText.trimWhitespaces(padded) == padded.trimmingCharacters(in: .whitespaces))
            #expect(GlobalSearchText.trimWhitespacesAndNewlines(padded) == padded.trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(GlobalSearchText.fastLowercased(padded).lowered == padded.lowercased())
            #expect(GlobalSearchCorpus.words("Foo\(ch)Bar") == Self.refWords("Foo\(ch)Bar"))

            var fastLines: [String] = []
            let multi = "  line1\(ch)line2  "
            GlobalSearchText.appendTrimmedLines(from: multi, into: &fastLines)
            let refLines = multi.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            #expect(fastLines == refLines, "mismatch for byte \(byte)")
        }
        // Unicode edge cases
        for sample in ["\u{00A0}hello\u{00A0}", "  café  ", "  e\u{0301}  ", "  \t🚀\u{2003}", "a\r\nb\r\n  \tc  "] {
            #expect(GlobalSearchText.trimWhitespaces(sample) == sample.trimmingCharacters(in: .whitespaces))
            #expect(GlobalSearchText.trimWhitespacesAndNewlines(sample) == sample.trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(GlobalSearchText.fastLowercased(sample).lowered == sample.lowercased())
            #expect(GlobalSearchCorpus.words(sample) == Self.refWords(sample))
        }
    }

    @Test func corpusHitsMatchReferenceAcrossMixedASCIIUnicodeAndLimits() async {
        let sources: [GlobalSearchCorpus.Source] = [
            .init(tabID: "t0", title: "Build Server — Alpha", terminal: { nil }, agent: nil),
            .init(tabID: "t1", title: "Café Notes 日本語", terminal: { nil }, agent: nil),
            .init(tabID: "t2", title: "Worker Beta", terminal: { nil }, agent: nil),
            .init(tabID: "t3", title: "Alpha Release 2", terminal: { nil }, agent: nil),
            .init(tabID: "t4", title: "CR\r\nTitle", terminal: { nil }, agent: nil),
        ]
        var corpus = GlobalSearchCorpus(titles: sources)
        corpus.apply(.init(index: 0, texts: [
            GlobalSearchCorpus.Content(origin: .transcript("claude"), lines: [
                "  Starting build pipeline  ",
                "ERROR: timeout connecting to database",
                "   ",
                "Retrying timeout on Alpha server",
                "Café timeout résumé",
            ]),
            GlobalSearchCorpus.Content(origin: .terminal, lines: [
                "terminal timeout line 1",
                "terminal\0nul timeout line 2",
                "terminal\r\ncrlf timeout line 3",
            ]),
        ], unreadable: false))
        corpus.apply(.init(index: 1, texts: [
            GlobalSearchCorpus.Content(origin: .terminal, lines: [
                "e\u{0301} decomposed accent match",
                "日本語 timeout test",
                "plain ASCII timeout line",
            ]),
        ], unreadable: false))
        corpus.apply(.init(index: 2, texts: [
            GlobalSearchCorpus.Content(origin: .terminal, lines: [
                "beta worker idle",
                "timeout error on beta worker",
            ]),
        ], unreadable: false))
        corpus.apply(.init(index: 3, texts: [
            GlobalSearchCorpus.Content(origin: .terminal, lines: [
                "release alpha ok",
            ]),
        ], unreadable: false))
        corpus.apply(.init(index: 4, texts: [
            GlobalSearchCorpus.Content(origin: .terminal, lines: [
                "line with\rcarriage return",
                "timeout after cr",
            ]),
        ], unreadable: false))

        let queries: [[String]] = [
            ["timeout"],
            ["timeout", "alpha"],
            ["alpha"],
            ["timeout", "error"],
            ["café"],
            ["é"],
            ["日本語"],
            ["TIMEOUT"],
            [""],
            ["timeout", ""],
            ["nonexistent"],
            ["\r"],
            ["\n"],
            ["e"],
            ["cr", "title"],
        ]

        for limit in [1, 2, 3, 10] {
            for words in queries {
                let actual = await corpus.hits(words, limit: limit)
                // Reference oracle directly over `corpus.documents` + `lines.map { $0.lowercased() }`.
                var refTitled: [GlobalSearchCorpus.Hit] = []
                var refOthers: [GlobalSearchCorpus.Hit] = []
                for doc in corpus.documents {
                    let rem = words.filter { !doc.loweredTitle.contains($0) }
                    var best: (line: String, origin: GlobalSearchCorpus.Origin)?
                    var count = 0
                    for text in doc.texts {
                        let lowered = text.lines.map { $0.lowercased() }
                        let needs = rem.isEmpty ? words : rem
                        for idx in lowered.indices.reversed() where needs.allSatisfy({ lowered[idx].contains($0) }) {
                            if best == nil { best = (text.lines[idx], text.origin) }
                            count += 1
                        }
                    }
                    if rem.isEmpty {
                        refTitled.append(.init(tabID: doc.tabID, line: best?.line, origin: best?.origin, count: count, titleMatched: true))
                    } else if let best {
                        refOthers.append(.init(tabID: doc.tabID, line: best.line, origin: best.origin, count: count, titleMatched: false))
                    }
                }
                let refAll = refTitled + refOthers
                let expectedHits = Array(refAll.prefix(limit))
                let expectedLimited = refAll.count > limit
                #expect(actual.hits == expectedHits, "hits mismatch for words=\(words) limit=\(limit)")
                #expect(actual.limited == expectedLimited, "limited mismatch for words=\(words) limit=\(limit)")
            }
        }
    }

    @Test func snippetAndNeedleMatchReferenceAcrossEdgeCases() {
        let lines = [
            "short line with TargetWord here",
            String(repeating: "a", count: 80) + "TargetWord" + String(repeating: "b", count: 140),
            String(repeating: "x", count: 200),
            "Café résumé TargetWord 日本語 " + String(repeating: "é", count: 80),
            "line with\r\ncrlf and TargetWord inside",
            "",
        ]
        let wordSets: [[String]] = [
            [],
            [""],
            ["targetword"],
            ["missing", "TARGETWORD"],
            ["missing"],
            ["café"],
            ["\r\n"],
            ["e\u{0301}"],
        ]
        for line in lines {
            for words in wordSets {
                #expect(GlobalSearchCorpus.snippet(line, words: words) == Self.refSnippet(line, words: words))
                #expect(GlobalSearchCorpus.needle(in: line, words: words) == Self.refNeedle(in: line, words: words))
            }
        }
    }

    @Test func searchLoadedHomeMatchesReferenceAcrossEdgeCases() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let transcripts: [String: [GlobalSearchChatHit.HomeMessage]] = [
            "c1": [
                .init(text: "  First Alpha message\nSecond BETA line  ", createdAt: base),
                .init(text: "Third line with alpha and beta\r\nFourth ALPHA BETA line\n   \n", createdAt: base.addingTimeInterval(60)),
            ],
            "c2": [
                .init(text: "Unicode café message\nNext line with alpha 🚀", createdAt: base.addingTimeInterval(120)),
            ],
            "c3": [
                .init(text: "No match here\u{000B}vertical tab alpha\u{000C}form feed", createdAt: base.addingTimeInterval(30)),
            ],
        ]
        let names = ["c1": "Chief One", "c2": "Chief Two"]

        for words in [["alpha"], ["alpha", "beta"], ["café"], ["ALPHA"], [""], ["missing"], ["beta", "second"]] {
            let actual = GlobalSearchChatSource.searchLoadedHome(transcripts: transcripts, names: names, words: words)
            let expected = Self.refSearchLoadedHome(transcripts: transcripts, names: names, words: words)
            #expect(actual == expected, "mismatch for words=\(words)")
        }
    }

    @Test func agentTranscriptParseLinesMatchesJSONSerializationAcrossEdgeCases() {
        let claudeJSONL = [
            // Noise lines skipped by fast pre-filter
            #"{"type":"progress","data":{"step":1}}"#,
            #"{"type":"file-history-snapshot","files":["a.swift"]}"#,
            // User string content with escapes & multi-line
            #"{"type":"user","message":{"role":"user","content":"  Fix the \"bug\"\nSecond line\twith tab  "}}"#,
            // Assistant block array with thinking + tool_use + text + surrogate emoji
            #"{"type":"assistant","uuid":"u1","message":{"content":[{"type":"thinking","thinking":"hmm"},{"type":"tool_use","name":"bash","input":{"cmd":"ls"}},{"type":"text","text":"Done! \uD83D\uDE80\nLine 2 \\ slash \/ ok"}]}}"#,
            // Wrapper skipped
            #"{"type":"user","message":{"content":"<system-reminder>secret</system-reminder>"}}"#,
            // Non-wrapper HTML kept
            #"{"type":"user","message":{"content":"<div>keep html</div>"}}"#,
            // isMeta variations
            #"{"type":"user","isMeta":true,"message":{"content":"hidden meta true"}}"#,
            #"{"type":"user","isMeta":false,"message":{"content":"visible meta false"}}"#,
            #"{"type":"user","isMeta":1,"message":{"content":"hidden meta numeric 1"}}"#,
            #"{"type":"user","isMeta":0,"message":{"content":"visible meta numeric 0"}}"#,
            // Duplicate keys (last wins)
            #"{"type":"system","type":"user","message":{"content":"duplicate key wins"}}"#,
            // Escaped key name (\u0074ype)
            #"{"\u0074ype":"user","message":{"content":"escaped key line"}}"#,
            // Non-object in content array -> [[String: Any]] cast fails -> []
            #"{"type":"assistant","message":{"content":["bad",{"type":"text","text":"ignored"}]}}"#,
            // Malformed / truncated JSON
            #"{"type":"user","message":{"content":"truncated""#,
            #"{"type":"user","message":{"content":"trailing comma"},}"#,
            // Unicode direct UTF-8
            #"{"type":"assistant","message":{"content":"Café 日本語 line"}}"#,
        ].joined(separator: "\n")

        let claudeData = Data(claudeJSONL.utf8)
        let actualClaude = AgentTranscriptText.parseLines(from: claudeData, harness: "claude")
        let expectedClaude = Self.refParseTranscript(data: claudeData, harness: "claude")
        #expect(actualClaude == expectedClaude)

        let codexJSONL = [
            #"{"type":"session_meta","payload":{"id":"1"}}"#,
            #"{"type":"response_item","payload":{"type":"reasoning","summary":"skip"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Run tests\nCheck perf"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"All green \u2705"}]}}"#,
            ##"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>skip</environment_context>"},{"type":"input_text","text":"# AGENTS.md\nskip"}]}}"##,
            #"{"type":"response_item","payload":{"type":"message","role":"system","content":[{"type":"input_text","text":"skip system role"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":["bad",{"type":"output_text","text":"skip"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"broken""#,
        ].joined(separator: "\n")

        let codexData = Data(codexJSONL.utf8)
        let actualCodex = AgentTranscriptText.parseLines(from: codexData, harness: "codex")
        let expectedCodex = Self.refParseTranscript(data: codexData, harness: "codex")
        #expect(actualCodex == expectedCodex)
    }
}
