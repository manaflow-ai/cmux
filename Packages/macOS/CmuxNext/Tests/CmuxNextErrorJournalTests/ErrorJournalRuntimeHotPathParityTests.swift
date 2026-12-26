@testable import CmuxNextErrorJournal
import Foundation
import Testing

struct ErrorJournalRuntimeHotPathParityTests {
    // MARK: - Deterministic PRNG for Fuzzing

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    // MARK: - 1. ErrorRedactor Exhaustive Parity

    @Test func errorRedactorFastPathMatchesReferenceWithZeroMismatches() {
        let redactor = ErrorRedactor()
        let edgeCases: [String] = [
            "",
            "plain log line without any punctuation or secrets",
            "load of /Users/a/one.json failed after 512 ms",
            "https://user:pass@example.com/path?a=1",
            "https://a@b@example.com/path",
            "https://@example.com/path",
            "https://foo://user:pw@host.test/x",
            "custom+scheme-1.2://u:p@host",
            "123://u:p@host",
            "Authorization: Bearer abc.def",
            "authorization = basic xyz\nnext line",
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\nHost: example.com",
            "Set-Cookie: a=1; b=2\nCookie: c=3",
            "Authorization:   \nnext",
            "Authorization: \n\nnext",
            "Authorization:\nnext",
            "Authorization:   ",
            "xAuthorization: safe",
            "bearer   tok_123._~+/=- end",
            "BEARER\ttok123",
            "bearer   \n",
            "xbearer tok123",
            "eyJabcdef.123456.xyz789",
            "eyJabcde.123456.xyz789",
            "xeyJabcdef.123456.xyz789",
            "sk-123456789012 sk_123456789012 sk123456789012 sk12345678901",
            "pk-abcdefghijkl rk_abcdefghijkl ghp_abcdefghijkl gho_abcdefghijkl",
            "ghu_abcdefghijkl ghs_abcdefghijkl ghr_abcdefghijkl github_pat_abcdefghijkl",
            "xoxb-123456789012 xoxp-123456789012 xoxz-123456789012 AKIA123456789012 ASIA123456789012",
            String(repeating: "A", count: 47),
            String(repeating: "A", count: 48),
            "prefix " + String(repeating: "aB0+/_=-", count: 6) + " suffix",
            "password=hunter2 next=1",
            "AWS_SECRET_ACCESS_KEY=abc MY_API_KEY=def secretAccessKey=ghi client_key=jkl sessionKey=mno",
            "completion_tokens=42 monkey=1 key=bare author=leo cookies=yum",
            #"provider {\"password\":\"escaped-pw\"} failed"#,
            #"credential {\"password\":\"prefix\\\"tail\"} ok"#,
            #"deep {\\\"token\\\":\\\"val\\\\\"more\\\"} ok"#,
            "password='single quoted' other=2",
            "password=\"unterminated\nnext=1",
            "?auth[token]=raw&access_token[]=acc&X-Amz-Signature=sig&auth%5Btoken%5D=enc",
            "a,apikey=secret1 b:apikey=secret2 c(apikey=secret3 d=1,apikey=secret4",
            "apikey=secret5 api+key=secret6 api%20key=secret7 api%ZZkey=secret8 api%=secret9",
            "url=https://example.test/?auth[token]=nested&foo=bar",
            "auth[password]=queryalpha tail completion_tokens=42",
            "auth[token]=question-left?tail completion_tokens=43",
            "auth[token]=comma-left,tail completion_tokens=44",
            "a=b=c=token=val1&code=val2#frag",
            ":token=val1 (apikey=val2 ,secret=val3",
            "unicode café password=secret token=abc",
            "auth%C3%A9token=secret",
            "http://Authorization%20a+b=",
            ":token=",
            "a=:token=",
        ]

        // All 128 ASCII bytes placed around key delimiters.
        var allCases = edgeCases
        for b in 0..<128 {
            let s = String(UnicodeScalar(UInt8(b)))
            allCases.append("a\(s)token=val\(s)b")
            allCases.append("a\(s)apikey=val\(s)b")
            allCases.append("a\(s)Authorization: val\(s)b")
            allCases.append("https://u\(s)p@h.test")
        }

        // 2,000 deterministic fuzzed strings combining tokens, delimiters, quotes, and headers.
        let fragments = [
            " ", "\t", "\n", "\r\n", ":", "=", "?", "&", "#", ";", ",", "(", ")", "{", "}", "\"", "'", "\\\"",
            "https://", "http://", "@", "Authorization", "Proxy-Authorization", "Cookie", "Set-Cookie",
            "Bearer", "eyJabcdef.123456.789abc", "sk-1234567890123", "AKIAABCDEFGHIJKL", "github_pat_123456789012",
            "password", "token", "secret", "api_key", "apikey", "APIKey", "secretAccessKey", "auth[token]",
            "auth%5Btoken%5D", "completion_tokens", "status", "page", "count", "val123", "foo", "bar",
            String(repeating: "x", count: 50), String(repeating: "y", count: 47), "a+b", "%ZZ", "%20",
        ]
        var rng = SplitMix64(state: 0x16B0_0001)
        for _ in 0..<2000 {
            let parts = rng.int(in: 2..<10)
            var s = ""
            for _ in 0..<parts {
                s += fragments[rng.int(in: 0..<fragments.count)]
            }
            allCases.append(s)
        }

        var mismatches = 0
        for sample in allCases {
            let expected = redactor.redactSlowPath(sample)
            let actual = redactor.redact(sample)
            if actual != expected {
                mismatches += 1
                #expect(actual == expected, "Redactor mismatch for \(sample.debugDescription)")
                if mismatches >= 10 { break }
            }
        }
        #expect(mismatches == 0)
    }

    // MARK: - 2. ErrorNormalizer Exhaustive Parity

    @Test func errorNormalizerFastPathMatchesReferenceWithZeroMismatches() {
        let normalizer = ErrorNormalizer(maxBytes: 1024)
        let shortNormalizer = ErrorNormalizer(maxBytes: 24)
        let zeroNormalizer = ErrorNormalizer(maxBytes: 0)

        let edgeCases: [String] = [
            "",
            "   ",
            " \t\n\r\u{0B}\u{0C} ",
            "plain error message",
            "  leading and   multiple\tspaces\nand\rlines  ",
            "\u{1b}[31mERROR\u{1b}[0m failed \u{1b}[1;33mnow\u{1b}[m broken\u{1b}[123",
            "hello \u{1b}[0m world",
            "at 2026-10-17T03:34:21.050714Z and 2026-10-17 03:34:21+08:00 and 2026-10-17T03:34:21-0500",
            "x2026-10-17T03:34:21Z 2026-10-17T03:34:21Zfoo 2026-10-17T03:34:21.abc",
            "uuid 01a15246-9cfe-7bc2-ad31-c8861e92290d and 01A15246-9CFE-7BC2-AD31-C8861E92290D",
            "x01a15246-9cfe-7bc2-ad31-c8861e92290d 01a15246-9cfe-7bc2-ad31-c8861e92290dx",
            "hex 0x1f 0XDEADbeef a0x1f 0x1g 0x",
            "url https://x.example/a?b=1 http://a://b://c HTTP://UPPER a:// ftp://host",
            "paths /Users/a/b.json /Users/ /Users// ~/a/b ~/ ~// /tmp/x /var/log/a /private/var/x /Applications/A/B /Library/L/x /opt/homebrew/x /System/S/x /Volumes/V/x /usr/bin/env",
            "quoted \"hello\" \"\" \"a\nb\" \"\(String(repeating: "a", count: 200))\" \"\(String(repeating: "a", count: 201))\"",
            "single 'hello' '' 'a\nb' '\(String(repeating: "b", count: 200))' '\(String(repeating: "b", count: 201))'",
            "ids ws_19bb371b a_abcdef a_abcde a_ABCDEF foo_bar_123456 deadbeef1 1a a1 DEADBEEF1 123456 abcdef",
            "nums 0 42 3.14 3. .5 1.2.3 -99",
            "unicode café took 512 ms at /Users/a/x.json",
        ]

        let fragments = [
            " ", "\t", "\n", "\u{1b}[31m", "\u{1b}[0m",
            "2026-10-17T03:34:21.123Z", "2026-10-17 03:34:21+02:00",
            "01a15246-9cfe-7bc2-ad31-c8861e92290d", "0x1f2a", "0XFF", "0x1g",
            "https://example.com/p?x=1", "ws_19bb371b", "foo_bar_abcdef", "a1b2c3", "12345", "3.14",
            "/Users/leo/file.txt", "/tmp/a/b", "~/proj/x", "/Users/", "/usr/local/bin",
            "\"quoted\"", "'single'", "\"unclosed", "failed", "request", "timeout", ":", ",", "(", ")", "[", "]",
        ]
        var rng = SplitMix64(state: 0x16B0_0002)
        var allCases = edgeCases
        for _ in 0..<2000 {
            let parts = rng.int(in: 1..<10)
            var s = ""
            for _ in 0..<parts {
                s += fragments[rng.int(in: 0..<fragments.count)]
            }
            allCases.append(s)
        }

        var mismatches = 0
        for sample in allCases {
            for norm in [normalizer, shortNormalizer, zeroNormalizer] {
                let expected = norm.templateSlowPath(sample)
                let actual = norm.template(sample)
                if actual != expected {
                    mismatches += 1
                    #expect(actual == expected, "Normalizer mismatch for \(sample.debugDescription)")
                    if mismatches >= 10 { break }
                }
            }
            if mismatches >= 10 { break }
        }
        #expect(mismatches == 0)
    }

    // MARK: - 3. LogLineParser Exhaustive Parity

    @Test func logLineParserFastPathMatchesReferenceWithZeroMismatches() {
        let parser = LogLineParser(source: "acpmux", file: "daemon.log")
        let logs: [String] = [
            [
                "2026-10-17T03:34:21.050714Z  INFO startup complete",
                "2026-10-17T03:34:22.000000Z  INFO WARNED ERRORS FATALITY CRITICALLY ignored",
                "2026-10-17T03:34:23Z  \u{1b}[33mWARN\u{1b}[0m plain-second warning",
                "2026-10-17T03:34:24.125000Z  W\u{1b}[0mARN mid-word ansi warning",
                "2026-10-17T03:34:25.500000Z  panicked at no_line_number ERROR fallback level",
                "2026-10-17T03:34:26.250000Z  thread 'main' panicked at src/main.rs:42:9:",
                "  \u{1b}[31massertion failed\u{1b}[0m",
                "2026-10-17T03:34:27Z  CRITICAL out of memory",
                "2026-10-17T03:34:28Z  FATAL shutdown",
                "2024-02-29T23:59:59.999999Z  ERROR leap day boundary",
                "2000-02-29T00:00:00.1Z  WARNING y2k leap day",
                "2026-01-01T00:00:00.1234567890Z  ERROR ten fractional digits",
                "1900-02-29T00:00:00Z  ERROR invalid leap day",
                "   2026-10-17T03:34:29Z  ERROR   ::--]  ",
                "2026-10-17T03:34:30Z  caféWARN not boundary",
                "2026-10-17T03:34:31Z  WARN café unicode msg",
                "2026-10-17T03:34:32Z  panicked at a.rs:10 inline panic message",
                "2026-10-17T03:34:33Z  panicked at no_colon panicked at real.rs:7:2 second panic",
            ].joined(separator: "\n"),
            "2026-10-17T03:34:21Z  ERROR crlf line one\r\n2026-10-17T03:34:22Z  WARN line two\n",
            "2026-10-17T03:34:21Z  panicked at file.rs:1:2:\n",
            "",
        ]

        for log in logs {
            let expected = parser.eventsSlowPath(in: log)
            let actual = parser.events(in: log)
            #expect(actual.count == expected.count)
            for (a, e) in zip(actual, expected) {
                #expect(a.source == e.source)
                #expect(a.level == e.level)
                #expect(a.message == e.message)
                #expect(a.topFrame == e.topFrame)
                #expect(a.context == e.context)
                #expect(abs(a.date.timeIntervalSince1970 - e.date.timeIntervalSince1970) < 0.001)
            }
        }
    }

    // MARK: - 4. CrashReportErrorSource Exhaustive Parity

    @Test func crashReportFastPathMatchesReferenceWithZeroMismatches() {
        let url = URL(fileURLWithPath: "/tmp/cmux NIGHTLY-2026-10-18.ips")
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        let samples: [String] = [
            """
            {"app_name":"cmux NIGHTLY","app_version":"1.2.3","bug_type":"309"}
            {"exception" : {"codes":"0x1","type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},"threads":[{"frames":[{"symbol":"GhosttySurface.draw"}]}]}
            """,
            """
            {"app_name":"acpmux","bug_type":"298"}
            {"threads":[{"frames":[{"symbol":"main"}]}]}
            """,
            """
            {"bug_type":"211"}
            {"exception":{"other":"x"},"exception":{"type":"EXC_CRASH"},"signal":"","signal":"SIGABRT","symbol":"abort"}
            """,
            "not json\n{}",
            "",
        ]
        for sample in samples {
            let data = Data(sample.utf8)
            let expected = CrashReportErrorSource.parseEventSlowPath(head: data, report: url, modified: modified)
            let actual = CrashReportErrorSource.parseEvent(head: data, report: url, modified: modified)
            #expect(actual.source == expected.source)
            #expect(actual.level == expected.level)
            #expect(actual.message == expected.message)
            #expect(actual.topFrame == expected.topFrame)
            #expect(actual.context == expected.context)
            #expect(actual.date == expected.date)
        }
    }

    // MARK: - 5. ErrorFingerprint & ErrorQuery Parity

    @Test func fingerprintAndQueryParity() {
        func referenceFingerprint(source: String, template: String, topFrame: String?) -> String {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in "\(source)\u{1f}\(template)\u{1f}\(topFrame ?? "")".utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
            let digits = String(hash, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }

        let fpCases: [(String, String, String?)] = [
            ("", "", nil),
            ("app", "boom", nil),
            ("acpmux", "load of <path> failed after <n> ms", "src/main.rs:42"),
            ("page:settings", "café naïve 🚀", "frame:1"),
        ]
        for (src, tmpl, frame) in fpCases {
            #expect(ErrorFingerprint(source: src, template: tmpl, topFrame: frame).hex == referenceFingerprint(source: src, template: tmpl, topFrame: frame))
        }

        let entries: [ErrorEntry] = [
            ErrorEntry(fingerprint: "f1", source: "page:settings", level: .warning, template: "theme missing", sample: "Theme Missing", topFrame: nil, context: [:], count: 1, firstMs: 1000, lastMs: 2000),
            ErrorEntry(fingerprint: "f2", source: "page", level: .error, template: "café failed", sample: "CAFÉ failed", topFrame: nil, context: [:], count: 5, firstMs: 1000, lastMs: 3000),
            ErrorEntry(fingerprint: "f3", source: "pages", level: .fault, template: "pool timeout", sample: "pool timeout at 5s", topFrame: nil, context: [:], count: 2, firstMs: 1000, lastMs: 4000),
        ]
        let queries: [ErrorQuery] = [
            ErrorQuery(sources: ["page"], minimumLevel: .warning),
            ErrorQuery(text: "THEME"),
            ErrorQuery(text: "café"),
            ErrorQuery(since: Date(timeIntervalSince1970: 2.5), minimumLevel: .error, text: "TIMEOUT"),
        ]
        for q in queries {
            let prep = ErrorQuery.Prepared(q)
            for e in entries {
                let refSince = q.since.map { e.lastMs >= Int64($0.timeIntervalSince1970 * 1000) } ?? true
                let refLevel = e.level >= q.minimumLevel
                let refSrc = q.sources.isEmpty || q.sources.contains(where: { e.source == $0 || e.source.hasPrefix($0 + ":") })
                let refTxt: Bool = if let t = q.text, !t.isEmpty {
                    e.template.range(of: t, options: .caseInsensitive) != nil || e.sample.range(of: t, options: .caseInsensitive) != nil
                } else {
                    true
                }
                let expected = refSince && refLevel && refSrc && refTxt
                #expect(prep.matches(e) == expected)
            }
        }
    }

    // MARK: - 6. Interleaved 5-Round BEFORE -> AFTER Benchmark

    @Test func interleavedBeforeAfterBenchmarks() {
        let rounds = 5
        let clock = ContinuousClock()
        let redactor = ErrorRedactor()
        let normalizer = ErrorNormalizer()
        let parser = LogLineParser(source: "acpmux", file: "daemon.log")

        // Corpus 1: clean error messages (typical non-secret log lines)
        let cleanMessages: [String] = (0..<500).map { i in
            "load of /Users/alice/projects/cmux/file_\(i).swift failed after \(10 + i) ms in ws_19bb371b"
        }

        // Corpus 2: mixed secret-bearing messages
        let secretMessages: [String] = (0..<500).map { i in
            switch i % 5 {
            case 0:
                return "request \(i) failed Authorization: Bearer sk-ant-abcdefghijklmnop\(i) https://u:pw\(i)@h.example/x?token=s3cret\(i)&a=1"
            case 1:
                return "provider {\"password\":\"escaped-pw-\(i)\"} failed ?auth[token]=raw\(i)&api_key=key\(i)"
            case 2:
                return "Cookie: session=abc\(i); csrf=def\(i) jwt eyJabcdef\(i).12345678.xyz78901"
            case 3:
                return "AWS_SECRET_ACCESS_KEY=mySecret\(i) completion_tokens=42 blob=\(String(repeating: "A", count: 52))"
            default:
                return "timeout waiting for host \(i) after \(i * 3) ms at 2026-10-17T03:34:21.123456Z"
            }
        }

        // Corpus 3: normalization corpus
        let normMessages: [String] = (0..<500).map { i in
            "2026-10-17T03:34:21.050714Z session 01a15246-9cfe-7bc2-ad31-c8861e92290d failed in ws_19bb371b at 0x1f\(i % 10) for /Users/a/proj/file\(i).json \"detail \(i)\" https://api.example.com/v1/\(i) after \(i).5 ms"
        }

        // Corpus 4: 10,000-line mixed daemon log (~700 KiB) with ANSI codes, warnings, errors, and panics
        var logLines: [String] = []
        logLines.reserveCapacity(10_000)
        for i in 0..<10_000 {
            if i % 500 == 0 {
                logLines.append("2026-10-17T03:34:26.250000Z  thread 'worker-\(i)' panicked at src/hub/session.rs:\(40 + i % 100):9:")
                logLines.append("  \u{1b}[31massertion failed for session \(i)\u{1b}[0m")
            } else if i % 40 == 0 {
                logLines.append("2026-10-17T03:34:21.100000Z  \u{1b}[31mERROR\u{1b}[0m pooled session \(i) failed: timeout after 5s")
            } else if i % 25 == 0 {
                logLines.append("2026-10-17T03:34:21.050714Z  \u{1b}[33mWARN\u{1b}[0m catalog refresh \(i): HTTP 404")
            } else if i % 5 == 0 {
                logLines.append("2026-10-17T03:34:21.050714Z  \u{1b}[32mINFO\u{1b}[0m heartbeat \(i) active_peers=4")
            } else {
                logLines.append("2026-10-17T03:34:21.050714Z  INFO heartbeat \(i) active_peers=4")
            }
        }
        let logText = logLines.joined(separator: "\n")

        // Corpus 5: 64 KiB .ips crash report
        let padding = String(repeating: "{\"imageOffset\":1234,\"imageIndex\":0,\"name\":\"frame\"},", count: 900)
        let ipsText = """
        {"app_name":"cmux NIGHTLY","app_version":"1.0.0","bug_type":"309","incident_id":"X"}
        {"captureTime":"2026-10-18","threads":[{"frames":[\(padding){"symbol":"GhosttySurface.draw"}]}],"exception":{"codes":"0x1","type":"EXC_BAD_ACCESS","signal":"SIGSEGV"}}
        """
        let ipsData = Data(ipsText.utf8)
        let ipsURL = URL(fileURLWithPath: "/tmp/cmux NIGHTLY.ips")
        let ipsDate = Date(timeIntervalSince1970: 1_800_000_000)

        // Corpus 6: 2,000 ErrorEntry objects for ErrorQuery
        let queryEntries: [ErrorEntry] = (0..<2000).map { (i: Int) -> ErrorEntry in
            let src = i % 4 == 0 ? "page:settings" : (i % 4 == 1 ? "acpmux" : "app")
            let lvl: ErrorLevel = i % 10 == 0 ? .fault : .error
            let st = i % 7 == 0 ? "TIMEOUT" : "500"
            return ErrorEntry(
                fingerprint: "fp\(i)",
                source: src,
                level: lvl,
                template: "request <n> to <url> failed with status <n> in <path>",
                sample: "request \(i) to https://example.com/\(i) failed with status \(st) in /Users/a/\(i)",
                topFrame: "File.swift:\(i)",
                context: [:],
                count: UInt64(i % 100 + 1),
                firstMs: Int64(i * 10),
                lastMs: Int64(i * 1000)
            )
        }
        let query = ErrorQuery(since: Date(timeIntervalSince1970: 100), sources: ["page", "acpmux"], minimumLevel: .error, text: "timeout", limit: 25)

        func measureInterleaved(
            name: String,
            before: () -> Int,
            after: () -> Int
        ) {
            var beforeMs: [Double] = []
            var afterMs: [Double] = []
            for r in 0..<rounds {
                var bHash = 0
                var aHash = 0
                if r % 2 == 0 {
                    let bDur = clock.measure { bHash = before() }
                    let aDur = clock.measure { aHash = after() }
                    beforeMs.append(durationMs(bDur))
                    afterMs.append(durationMs(aDur))
                } else {
                    let aDur = clock.measure { aHash = after() }
                    let bDur = clock.measure { bHash = before() }
                    beforeMs.append(durationMs(bDur))
                    afterMs.append(durationMs(aDur))
                }
                #expect(aHash == bHash, "Benchmark parity mismatch in \(name)")
            }
            let bMed = median(beforeMs)
            let aMed = median(afterMs)
            let speedup = bMed / max(aMed, 1e-6)
            let label = name.padding(toLength: 36, withPad: " ", startingAt: 0)
            print(String(format: "BENCH %@ BEFORE=%7.2f ms  AFTER=%7.2f ms  SPEEDUP=%6.2fx", label, bMed, aMed, speedup))
        }

        measureInterleaved(
            name: "ErrorRedactor.redact (clean)",
            before: {
                var acc = 0
                for _ in 0..<10 {
                    for s in cleanMessages { acc &+= redactor.redactSlowPath(s).utf8.count }
                }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<10 {
                    for s in cleanMessages { acc &+= redactor.redact(s).utf8.count }
                }
                return acc
            }
        )

        measureInterleaved(
            name: "ErrorRedactor.redact (secrets)",
            before: {
                var acc = 0
                for _ in 0..<4 {
                    for s in secretMessages { acc &+= redactor.redactSlowPath(s).utf8.count }
                }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<4 {
                    for s in secretMessages { acc &+= redactor.redact(s).utf8.count }
                }
                return acc
            }
        )

        measureInterleaved(
            name: "ErrorNormalizer.template",
            before: {
                var acc = 0
                for _ in 0..<4 {
                    for s in normMessages { acc &+= normalizer.templateSlowPath(s).utf8.count }
                }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<4 {
                    for s in normMessages { acc &+= normalizer.template(s).utf8.count }
                }
                return acc
            }
        )

        measureInterleaved(
            name: "LogLineParser.events (10k lines)",
            before: { parser.eventsSlowPath(in: logText).count },
            after: { parser.events(in: logText).count }
        )

        measureInterleaved(
            name: "CrashReport.parseEvent (64KiB)",
            before: {
                var acc = 0
                for _ in 0..<50 {
                    let e = CrashReportErrorSource.parseEventSlowPath(head: ipsData, report: ipsURL, modified: ipsDate)
                    acc &+= e.message.utf8.count &+ (e.topFrame?.utf8.count ?? 0)
                }
                return acc
            },
            after: {
                var acc = 0
                for _ in 0..<50 {
                    let e = CrashReportErrorSource.parseEvent(head: ipsData, report: ipsURL, modified: ipsDate)
                    acc &+= e.message.utf8.count &+ (e.topFrame?.utf8.count ?? 0)
                }
                return acc
            }
        )

        measureInterleaved(
            name: "ErrorQuery.Prepared (2k x 40)",
            before: {
                var hits = 0
                for _ in 0..<40 {
                    for e in queryEntries {
                        if let since = query.since, e.lastMs < Int64(since.timeIntervalSince1970 * 1000) { continue }
                        if e.level < query.minimumLevel { continue }
                        if !query.sources.isEmpty, !query.sources.contains(where: { e.source == $0 || e.source.hasPrefix($0 + ":") }) { continue }
                        if let text = query.text, !text.isEmpty,
                           e.template.range(of: text, options: .caseInsensitive) == nil,
                           e.sample.range(of: text, options: .caseInsensitive) == nil { continue }
                        hits += 1
                    }
                }
                return hits
            },
            after: {
                var hits = 0
                for _ in 0..<40 {
                    let prepared = ErrorQuery.Prepared(query)
                    for e in queryEntries where prepared.matches(e) { hits += 1 }
                }
                return hits
            }
        )
    }

    private func durationMs(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    private func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        return s[s.count / 2]
    }
}
