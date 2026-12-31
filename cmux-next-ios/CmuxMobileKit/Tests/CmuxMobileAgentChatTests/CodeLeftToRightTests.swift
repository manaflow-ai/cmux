#if canImport(UIKit)
import CmuxMobileMarkdown
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Code and diffs read left to right in every language. On an Arabic phone the native rows' code
/// paragraphs were `.natural`, which follows the phone's direction: each line was right-aligned,
/// so a shorter line sat further right than the next ("FRAME_9" right of "FRAME_10"), and a diff's
/// "−"/"+" landed mid-row.
@Suite struct CodeLeftToRightTests {
    private func paragraph(_ text: NSAttributedString) -> NSParagraphStyle? {
        text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
    }

    @Test func nativeCodeAndDiffParagraphsAreLeftToRight() throws {
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for language in ["rust", "diff", ""] {
            let style = try #require(paragraph(ChatNativeLayout.codeText("pub const A: u8 = 1;\n+b", language: language, font: font, lineSpacing: 6)))
            #expect(style.alignment == .left, "\(language)")
            #expect(style.baseWritingDirection == .leftToRight, "\(language)")
        }
        let markdown = try #require(paragraph(NativeMarkdownLayout.codeText("let x = 1", language: "swift", font: font, lineHeight: 19)))
        #expect(markdown.alignment == .left)
        #expect(markdown.baseWritingDirection == .leftToRight)
    }
}
#endif
