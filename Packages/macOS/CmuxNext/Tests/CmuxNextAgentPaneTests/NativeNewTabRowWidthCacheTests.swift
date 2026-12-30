import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct NativeNewTabRowWidthCacheTests {
    @Test func rowViewCachesLabelWidthsAcrossRepeatedLayouts() throws {
        let row = NativeNewTabRowView(frame: NSRect(x: 0, y: 0, width: 360, height: NativeNewTabRowView.height))
        let cache = NSCache<NSString, NSImage>()
        let item = NativeNewTabRowContent(.open("https://example.com"), strings: NativeNewTabStrings())
        row.show(item, selected: false, images: cache)
        row.layoutSubtreeIfNeeded()
        let firstTitle = try #require(row.cachedTitleWidth)
        let firstHint = try #require(row.cachedHintWidth)
        #expect(firstTitle.text == item.title)
        #expect(firstHint.text == item.hint)

        row.setFrameSize(NSSize(width: 420, height: NativeNewTabRowView.height))
        row.layoutSubtreeIfNeeded()
        #expect(row.cachedTitleWidth?.width == firstTitle.width)
        #expect(row.cachedHintWidth?.width == firstHint.width)
    }
}
