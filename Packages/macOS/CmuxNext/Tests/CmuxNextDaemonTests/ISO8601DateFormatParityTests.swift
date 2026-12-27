@testable import CmuxNextDaemon
import Foundation
import Testing

struct ISO8601DateFormatParityTests {
    @Test func cloudMessageRequestDateParsesPlainFractionalAndOffsetISO8601() {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let valid = [
            "2026-12-23T14:00:00Z",
            "2026-12-23T14:00:00.125Z",
            "2026-12-23T14:00:00+02:00",
            "2026-12-23T14:00:00-08:00",
            "2026-12-23T14:00:00.500+02:00",
        ]
        for sample in valid {
            let parsed = CloudMessageRequest.date(sample)
            let expected = fractional.date(from: sample) ?? plain.date(from: sample)
            #expect(parsed != nil, "expected \(sample) to parse")
            if let parsed, let expected {
                #expect(abs(parsed.timeIntervalSince1970 - expected.timeIntervalSince1970) < 0.001)
            }
        }
        #expect(CloudMessageRequest.date("") == nil)
        #expect(CloudMessageRequest.date("not-a-date") == nil)
    }

    @Test func iso8601FormatStyleMatchesISO8601DateFormatterOutput() {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        for ts: TimeInterval in [0, -86_400, 1_766_500_123.0, 1_766_500_123.4, 1_766_500_123.999] {
            let date = Date(timeIntervalSince1970: ts)
            #expect(date.formatted(.iso8601) == plain.string(from: date))
            #expect(date.formatted(fractionalStyle) == fractional.string(from: date))
        }
    }
}
