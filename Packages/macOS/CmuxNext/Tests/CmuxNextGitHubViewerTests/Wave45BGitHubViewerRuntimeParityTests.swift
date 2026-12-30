import Foundation
import Testing
@testable import CmuxNextGitHubViewer

@Suite("Wave45B GitHubViewer Runtime Parity")
nonisolated struct Wave45BGitHubViewerRuntimeParityTests {
    private static func refDuration(_ start: Any?, _ end: Any?) -> Double? {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        guard let s = (start as? String).flatMap({ try? style.parse($0) }),
              let e = (end as? String).flatMap({ try? style.parse($0) }),
              e >= s else { return nil }
        return e.timeIntervalSince(s)
    }

    private static func refState(status: String?, conclusion: String?) -> String {
        switch status?.uppercased() {
        case "IN_PROGRESS": return "running"
        case "QUEUED", "WAITING", "PENDING", "REQUESTED": return "queued"
        default: break
        }
        switch conclusion?.uppercased() {
        case "SUCCESS", "NEUTRAL": return "passed"
        case "SKIPPED": return "skipped"
        case nil, "": return "queued"
        default: return "failed"
        }
    }

    private static func refExcerpt(of data: Data) -> String {
        let tail = data.count > GitHubJobFailure.maximumLog ? data.suffix(GitHubJobFailure.maximumLog) : data
        let text = String(decoding: tail, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var line = String(line.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            if line.count > 29, line.prefix(4).allSatisfy(\.isNumber), let space = line.firstIndex(of: " "),
               line.distance(from: line.startIndex, to: space) <= 30 {
                line = String(line[line.index(after: space)...])
            }
            return line
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let end = (lines.lastIndex { $0.contains("##[error]") }).map { $0 + 1 } ?? lines.count
        let kept = lines[max(0, end - GitHubJobFailure.maximumLines)..<end].map { $0.replacingOccurrences(of: "##[error]", with: "") }
        let joined = kept.joined(separator: "\n")
        return joined.count > GitHubJobFailure.maximumCharacters ? String(joined.suffix(GitHubJobFailure.maximumCharacters)) : joined
    }

    @Test func durationParityMatrix() {
        let stamps: [String] = [
            "2026-11-07T08:00:00Z", "2026-11-07T08:02:15Z", "2026-11-07T09:30:45Z",
            "2024-02-29T23:59:59Z", "2024-03-01T00:00:01Z", "2025-02-28T23:59:59Z",
            "2025-02-29T00:00:00Z", "2000-02-29T12:00:00Z", "1970-01-01T00:00:00Z",
            "2026-11-07T08:00:00+00:00", "2026-11-07T01:00:00-07:00", "2026-11-07T13:30:00+0530",
            "2026-11-07T08:00:00.250Z", "2026-11-07T24:00:00Z", "2026-11-07t08:00:00z",
            "2026-11-07T08:00:00+23:59", "not-a-date", "", "2026-13-01T00:00:00Z",
        ]
        var count = 0
        for s in stamps {
            for e in stamps {
                let expected = Self.refDuration(s, e)
                let actual = GitHubChecks.duration(s, e)
                if let expected, let actual {
                    #expect(abs(actual - expected) < 1e-6)
                } else {
                    #expect(actual == expected)
                }
                count += 1
            }
        }
        #expect(count == stamps.count * stamps.count)
        #expect(GitHubChecks.duration(nil, "2026-11-07T08:00:00Z") == nil)
        #expect(GitHubChecks.duration(123, "2026-11-07T08:00:00Z") == nil)
    }

    @Test func stateAndFailingStepParity() {
        let statuses: [String?] = [nil, "", "IN_PROGRESS", "in_progress", "In_Progress", "QUEUED", "queued", "WAITING", "PENDING", "REQUESTED", "COMPLETED", "completed", "OTHER"]
        let conclusions: [String?] = [nil, "", "SUCCESS", "success", "NEUTRAL", "neutral", "SKIPPED", "skipped", "FAILURE", "failure", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED"]
        for status in statuses {
            for conclusion in conclusions {
                #expect(GitHubChecks.state(status: status, conclusion: conclusion) == Self.refState(status: status, conclusion: conclusion))
            }
        }
        let stepPayloads = [
            #"{"steps":[{"name":"Checkout","conclusion":"success"},{"name":"Test","conclusion":"FAILURE"}]}"#,
            #"{"steps":[{"name":"Build","conclusion":"Timed_Out"},{"name":"Cleanup","conclusion":"cancelled"}]}"#,
            #"{"steps":[{"name":"A","conclusion":"CANCELLED"}]}"#,
            #"{"steps":[{"name":"A","conclusion":"success"},{"name":"B","conclusion":"skipped"}]}"#,
            #"{"steps":[]}"#,
            #"not-json"#,
        ]
        let expectedNames: [String?] = ["Test", "Build", "A", nil, nil, nil]
        for (payload, expected) in zip(stepPayloads, expectedNames) {
            #expect(GitHubJobFailure.failingStep(Data(payload.utf8)) == expected)
        }
    }

    @Test func excerptParityEdgeCasesAndLargeLogs() {
        var cases: [Data] = [
            Data(),
            Data("\n".utf8),
            Data("\n\n\n".utf8),
            Data("\r\n\r\n".utf8),
            Data("a\n".utf8),
            Data("\na\n".utf8),
            Data("2026-11-07T08:01:02.1234567Z \n".utf8),
            Data("2026-11-07T08:01:02.1234567Z hello\r\n2026-11-07T08:01:03.1234567Z ##[error]boom\r\n\r\n".utf8),
            Data("2026-11-07##[error]0000000000 stripped error marker\n2026-11-07T08:01:02.1234567Z normal line\n".utf8),
            Data("2026-11-07T08:01:02.1234567Z ##[error]first\n2026-11-07##[error]0000000000 stripped later\nplain tail\n".utf8),
            Data("2026-11-07T08:01:02.1234567Z café naïve 日本語 🚀\n2026-11-07T08:01:03.1234567Z ##[error]échec résumé\n".utf8),
            Data([0xFF, 0xFE, 0x32, 0x30, 0x32, 0x36, 0x20, 0x62, 0x61, 0x64, 0x0A, 0x23, 0x23, 0x5B, 0x65, 0x72, 0x72, 0x6F, 0x72, 0x5D, 0x6F, 0x6B]),
            Data(repeating: 0x0D, count: 16),
            Data((0..<120).map { "2026-11-07T08:01:02.1234567Z line \($0) " + String(repeating: "x", count: 220) }.joined(separator: "\n").utf8),
        ]
        // Logs with 1..40 lines and error at varying positions
        for lineCount in [1, 2, 5, 23, 24, 25, 40] {
            for errIdx in [-1, 0, lineCount / 2, lineCount - 1] {
                var lines: [String] = []
                for i in 0..<lineCount {
                    let prefix = (i % 3 == 0) ? "2026-11-07T08:01:02.1234567Z " : ""
                    let body = (i == errIdx) ? "##[error]failed at \(i) ##[error]again" : "step \(i) output"
                    lines.append(prefix + body + (i % 2 == 0 ? "\r" : ""))
                }
                cases.append(Data((lines.joined(separator: "\n") + "\n\r\n").utf8))
            }
        }
        // Over-512KB log truncated mid-line
        let chunk = "2026-11-07T08:01:02.1234567Z building target module alpha beta gamma delta\r\n"
        var big = String(repeating: chunk, count: 7500)
        big += "2026-11-07T08:01:03.1234567Z ##[error]fatal compiler failure\r\n"
        big += String(repeating: chunk, count: 200)
        cases.append(Data(big.utf8))

        for sample in cases {
            #expect(GitHubJobFailure.excerpt(of: sample) == Self.refExcerpt(of: sample))
        }
    }
}
