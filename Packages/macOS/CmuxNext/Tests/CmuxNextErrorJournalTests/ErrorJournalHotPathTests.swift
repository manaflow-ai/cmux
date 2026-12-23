@testable import CmuxNextErrorJournal
import Foundation
import Testing

struct ErrorJournalHotPathTests {
    @Test func logLineParserHandlesEdgeCasesAnsiTimestampsAndFallthrough() {
        let log = [
            "2026-10-17T03:34:21.050714Z  INFO startup complete",
            "2026-10-17T03:34:22.000000Z  INFO WARNED ERRORS FATALITY CRITICALLY ignored",
            "2026-10-17T03:34:23Z  \u{1b}[33mWARN\u{1b}[0m plain-second warning",
            "2026-10-17T03:34:24.125000Z  W\u{1b}[0mARN mid-word ansi warning",
            "2026-10-17T03:34:25.500000Z  panicked at no_line_number ERROR fallback level",
            "2026-10-17T03:34:26.250000Z  thread 'main' panicked at src/main.rs:42:9:",
            "  \u{1b}[31massertion failed\u{1b}[0m",
            "2026-10-17T03:34:27Z  CRITICAL out of memory",
            "2026-10-17T03:34:28Z  FATAL shutdown",
            "plain line without timestamp WARNING trailing",
        ].joined(separator: "\n")

        let events = LogLineParser(source: "acpmux", file: "daemon.log").events(in: log)
        #expect(events.count == 7)

        #expect(events[0].level == .warning)
        #expect(events[0].message == "plain-second warning")
        #expect(abs(events[0].date.timeIntervalSince1970 - 1_792_208_063) < 0.01)

        #expect(events[1].level == .warning)
        #expect(events[1].message == "mid-word ansi warning")
        #expect(abs(events[1].date.timeIntervalSince1970 - 1_792_208_064.125) < 0.01)

        #expect(events[2].level == .error)
        #expect(events[2].message == "fallback level")

        #expect(events[3].level == .fault)
        #expect(events[3].topFrame == "src/main.rs:42")
        #expect(events[3].message == "panic: assertion failed")
        #expect(abs(events[3].date.timeIntervalSince1970 - 1_792_208_066.25) < 0.01)

        #expect(events[4].level == .fault)
        #expect(events[4].message == "out of memory")

        #expect(events[5].level == .fault)
        #expect(events[5].message == "shutdown")

        #expect(events[6].level == .warning)
        #expect(events[6].message == "trailing")
    }

    @Test func logLineParserPreservesLargeMixedLogAccuracy() {
        var lines: [String] = []
        lines.reserveCapacity(2000)
        for index in 0..<2000 {
            if index % 200 == 0 {
                lines.append("2026-10-17T03:34:21.100000Z  ERROR failed request \(index)")
            } else {
                lines.append("2026-10-17T03:34:21.050000Z  INFO heartbeat \(index)")
            }
        }
        let events = LogLineParser(source: "acpmux", file: "daemon.log").events(in: lines.joined(separator: "\n"))
        #expect(events.count == 10)
        #expect(events.first?.message == "failed request 0")
        #expect(events.last?.message == "failed request 1800")
    }

    @Test func cachedRedactorAndNormalizerProduceConsistentResults() {
        let firstRedactor = ErrorRedactor()
        let secondRedactor = ErrorRedactor()
        #expect(firstRedactor.rulesDigest == secondRedactor.rulesDigest)
        let sample = "Authorization: Bearer secret_token_123456 https://user:pass@example.com/?api_key=xyz"
        #expect(firstRedactor.redact(sample) == secondRedactor.redact(sample))
        #expect(!firstRedactor.redact(sample).contains("secret_token_123456"))
        #expect(!firstRedactor.redact(sample).contains("pass"))

        let shortNormalizer = ErrorNormalizer(maxBytes: 16)
        let fullNormalizer = ErrorNormalizer(maxBytes: 1024)
        let message = "failed in ws_19bb371b after 42 ms at /Users/a/file.txt"
        #expect(fullNormalizer.template(message) == "failed in <id> after <n> ms at <path>")
        #expect(shortNormalizer.template(message).utf8.count <= 19)
    }
}
