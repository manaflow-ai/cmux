@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct TooltipFirstLineTests {
    @Test func firstLineMatchesSplitParityOnEdgeCases() {
        let cases = [
            "",
            "\n\n",
            "\r\n\r\n",
            "  hello world  ",
            "\n\n  leading newlines  \nsecond line",
            "   \nsecond line after blank spaces",
            "line1\r\nline2\r\nline3",
            "single",
        ]
        for input in cases {
            let expected = input.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            #expect(TooltipContentView.firstLine(input) == expected, "mismatch for \(input.debugDescription)")
        }
    }
}
