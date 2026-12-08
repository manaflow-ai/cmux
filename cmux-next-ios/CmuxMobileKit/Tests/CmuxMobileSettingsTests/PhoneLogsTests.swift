import Foundation
import Testing

#if os(iOS)
@testable import CmuxMobileSettings

/// Settings → Help → Copy Logs: the report never grows past its caps, however long the log is.
@Suite struct PhoneLogsTests {
    @Test func aShortReportIsLeftAlone() {
        let lines = ["cmux 1 (2) id", "iOS 27", "", "a", "b"]
        #expect(PhoneLogs.capped(lines) == lines.joined(separator: "\n"))
    }

    @Test func aHugeReportKeepsItsHeaderAndTheNewestLinesWithinTheByteCap() {
        let header = ["cmux 1 (2) id", "iOS 27", ""]
        let body = (0..<5_000).map { "line \($0) " + String(repeating: "x", count: 200) }
        let text = PhoneLogs.capped(header + body, maxBytes: 20_000)
        #expect(text.utf8.count <= 20_000)
        #expect(text.hasPrefix("cmux 1 (2) id\niOS 27\n"))
        #expect(text.contains("older lines left out"))
        #expect(text.hasSuffix("line 4999 " + String(repeating: "x", count: 200)))
        #expect(!text.contains("line 0 "))
    }

    @Test func aLongLineIsCutWithAnEllipsis() {
        let clipped = PhoneLogs.clip(String(repeating: "y", count: 5_000))
        #expect(clipped.count == PhoneLogs.maxLineCharacters + 1)
        #expect(clipped.hasSuffix("…"))
        #expect(PhoneLogs.clip("short") == "short")
    }

    @Test func theDefaultCapIsQuarterOfAMegabyte() {
        #expect(PhoneLogs.maxReportBytes == 262_144)
    }
}
#endif
