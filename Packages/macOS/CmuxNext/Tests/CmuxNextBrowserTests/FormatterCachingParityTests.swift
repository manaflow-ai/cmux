import CmuxNextBrowser
import Foundation
import Testing

nonisolated struct FormatterCachingParityTests {
    @Test func omniboxCalculatorFormatMatchesFreshNumberFormatterAcrossCallsAndThreads() async {
        let samples: [Double] = [0, 42, -7, 1.0 / 3.0, 0.125, 123456.7890123, 1e15 + 0.5, -0.000123456789]
        let expected: [String] = samples.map { value in
            if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.usesGroupingSeparator = false
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.usesSignificantDigits = true
            formatter.maximumSignificantDigits = 10
            return formatter.string(from: NSNumber(value: value)) ?? String(value)
        }
        for _ in 0..<3 {
            #expect(samples.map(OmniboxCalculator.format) == expected)
        }
        await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 {
                group.addTask { samples.map(OmniboxCalculator.format) }
            }
            for await result in group {
                #expect(result == expected)
            }
        }
    }

    @Test func browserCookieHTTPDateMatchesRFC1123() {
        let dates = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 1_794_850_860),
        ]
        let reference = DateFormatter()
        reference.locale = Locale(identifier: "en_US_POSIX")
        reference.timeZone = TimeZone(secondsFromGMT: 0)
        reference.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        for date in dates {
            let formatted = BrowserCookie.httpDate(date)
            #expect(formatted == reference.string(from: date))
            #expect(BrowserCookie.httpDate(date) == formatted)
        }
    }

    @Test func iso8601FormatStyleMatchesISO8601DateFormatter() throws {
        let date = Date(timeIntervalSince1970: 1_794_850_860)
        #expect(date.formatted(.iso8601) == ISO8601DateFormatter().string(from: date))

        let fractionalDate = Date(timeIntervalSince1970: 1_794_850_860.125)
        let refFractional = ISO8601DateFormatter()
        refFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        #expect(style.format(fractionalDate) == refFractional.string(from: fractionalDate))

        let inputs = ["2026-11-16T17:41:00Z", "2026-11-16T17:41:00.125Z", "2026-11-16T10:41:00-07:00"]
        for input in inputs {
            let parsed = (try? style.parse(input)) ?? (try? Date(input, strategy: .iso8601))
            let expected = refFractional.date(from: input) ?? ISO8601DateFormatter().date(from: input)
            #expect(parsed == expected)
        }
    }
}
