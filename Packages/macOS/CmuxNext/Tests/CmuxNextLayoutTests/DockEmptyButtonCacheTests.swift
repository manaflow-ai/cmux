import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct DockEmptyButtonCacheTests {
    @Test func dockEmptyButtonCachesStyledTitleAndInvalidatesOnPlainTitleReset() throws {
        let button = DockEmptyButton(title: "New Chat", target: nil, action: nil)
        let font = NSFont.systemFont(ofSize: 13)
        button.applyStyledTitle(color: .secondaryLabelColor, font: font)
        let firstAttr = button.attributedTitle
        #expect(button.cachedTitleKey?.title == "New Chat")

        button.applyStyledTitle(color: .secondaryLabelColor, font: font)
        #expect(button.attributedTitle === firstAttr)

        // Resetting plain title invalidates cache so styled attributes are re-applied.
        button.title = "New Chat"
        #expect(button.cachedTitleKey == nil)
        button.applyStyledTitle(color: .secondaryLabelColor, font: font)
        #expect(button.cachedTitleKey?.title == "New Chat")
        let fg = button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(fg == .secondaryLabelColor)
    }
}
