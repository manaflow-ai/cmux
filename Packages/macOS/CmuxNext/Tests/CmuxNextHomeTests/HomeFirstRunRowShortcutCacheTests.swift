import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeFirstRunRowShortcutCacheTests {
    @Test func cachesShortcutWidthAcrossLayoutsAndInvalidatesOnShortcutOrScaleChange() throws {
        let row = HomeFirstRunRow(title: "New Agent", icon: .agentChat)
        row.frame = NSRect(x: 0, y: 0, width: 320, height: 28)
        row.shortcut = "⇧⌘N"
        row.layoutSubtreeIfNeeded()

        let first = try #require(row.cachedShortcutTextWidth)
        let expectedFirst = ceil(("⇧⌘N" as NSString).size(withAttributes: [.font: first.font]).width)
        #expect(first.text == "⇧⌘N")
        #expect(first.width == expectedFirst)

        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        let second = try #require(row.cachedShortcutTextWidth)
        #expect(second.text == first.text)
        #expect(second.font == first.font)
        #expect(second.width == first.width)

        row.shortcut = "⌘T"
        row.layoutSubtreeIfNeeded()
        let updated = try #require(row.cachedShortcutTextWidth)
        #expect(updated.text == "⌘T")
        #expect(updated.width == ceil(("⌘T" as NSString).size(withAttributes: [.font: updated.font]).width))

        row.applyScale(1.5)
        row.layoutSubtreeIfNeeded()
        let scaled = try #require(row.cachedShortcutTextWidth)
        #expect(scaled.font.pointSize > updated.font.pointSize)
        #expect(scaled.width > updated.width)
    }
}
