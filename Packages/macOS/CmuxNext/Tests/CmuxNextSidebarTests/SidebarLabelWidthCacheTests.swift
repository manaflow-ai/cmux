import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarLabelWidthCacheTests {
    @Test func cachesLabelWidthPerTextFontAndInsetAndInvalidatesOnChange() throws {
        var cache = SidebarLabelWidthCache()
        let label = ChromeLabel(labelWithString: "1:26 AM")
        label.font = NSFont.systemFont(ofSize: 11)

        let first = cache.width(for: label, inset: 2)
        let entry1 = try #require(cache.cached)
        #expect(entry1.text == "1:26 AM")
        #expect(entry1.width == first)

        let second = cache.width(for: label, inset: 2)
        #expect(second == first)

        label.setString("12:59 PM")
        let updated = cache.width(for: label, inset: 2)
        let entry2 = try #require(cache.cached)
        #expect(entry2.text == "12:59 PM")
        #expect(updated >= first)

        label.font = NSFont.systemFont(ofSize: 15)
        let larger = cache.width(for: label, inset: 2)
        #expect(larger > updated)
    }
}
