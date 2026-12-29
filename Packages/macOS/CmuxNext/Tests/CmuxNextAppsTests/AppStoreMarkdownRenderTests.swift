import AppKit
@testable import CmuxNextApps
import Testing

/// Verifies ``AppStoreMarkdownView/render(_:)`` builds headings, bullets, code, italic/bold runs,
/// and links directly into one attributed string without losing formatting.
@MainActor @Suite struct AppStoreMarkdownRenderTests {
    @Test func rendersBlocksAndInlineFormatting() throws {
        let markdown = [
            "# Title",
            "",
            "A *first* and *second* italic, **bold**, `code`, and [link](https://cmux.com).",
            "",
            "- Bullet item",
            "",
            "```",
            "let x = 1",
            "```",
        ].joined(separator: "\n")
        let blocks = AppStoreMarkdownBlock.parse(markdown)
        let rendered = AppStoreMarkdownView.render(blocks)
        let plain = rendered.string
        #expect(plain.contains("Title"))
        #expect(plain.contains("•\tBullet item"))
        #expect(plain.contains("let x = 1"))

        let firstItalicRange = try #require(plain.range(of: "first"))
        let firstNSRange = NSRange(firstItalicRange, in: plain)
        let firstFont = try #require(rendered.attribute(.font, at: firstNSRange.location, effectiveRange: nil) as? NSFont)
        #expect(NSFontManager.shared.traits(of: firstFont).contains(.italicFontMask))

        let linkRange = try #require(plain.range(of: "link"))
        let linkNSRange = NSRange(linkRange, in: plain)
        let linkValue = rendered.attribute(.link, at: linkNSRange.location, effectiveRange: nil)
        #expect(linkValue != nil)
    }
}
