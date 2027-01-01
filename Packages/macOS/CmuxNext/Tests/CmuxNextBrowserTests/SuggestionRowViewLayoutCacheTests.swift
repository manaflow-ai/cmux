import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@MainActor
@Suite struct SuggestionRowViewLayoutCacheTests {
    @Test func cachesLayoutKeyAndIconTintAcrossRepeatPasses() {
        _ = NSApplication.shared
        let suggestion = BrowserSuggestion(kind: .navigate, title: "cmux.com", detail: "cmux.com", url: URL(string: "https://cmux.com")!, score: 1)
        let row = SuggestionRowView(suggestion: suggestion)
        row.frame = NSRect(x: 0, y: 0, width: 420, height: 32)
        row.layout()

        let firstKey = row.appliedLayoutKey
        let firstTint = row.appliedIconTint
        #expect(firstKey != nil)
        #expect(firstTint != nil)

        row.layout()
        #expect(row.appliedLayoutKey == firstKey)

        row.frame = NSRect(x: 0, y: 0, width: 480, height: 32)
        row.layout()
        #expect(row.appliedLayoutKey != firstKey)
    }
}
