import AppKit
@testable import CmuxNextBrowser
import Testing

/// Verifies ``SuggestionCardView`` reuses its ring-cut ``CGPath`` across unchanged layouts and
/// ``PromptBarView/attributedMarked(_:baseFont:emphasizedFont:lineSpacing:paragraphSpacing:)``
/// reuses its shared default paragraph style.
@MainActor @Suite struct SuggestionCardPathCacheAndPromptStyleTests {
    @Test func suggestionCardReusesRingCutPathWhenGeometryUnchanged() throws {
        let panel = SuggestionCardView(frame: NSRect(x: 0, y: 0, width: 400, height: 199))
        panel.cardFrame = NSRect(x: 0, y: 0, width: 400, height: 164)
        panel.ringFrame = NSRect(x: 0, y: 164, width: 400, height: 35)
        panel.ringHole = NSRect(x: 0, y: 164, width: 400, height: 30)
        panel.layout()

        let firstPath = try #require(panel.ringCut.path)
        panel.layout()
        let secondPath = try #require(panel.ringCut.path)
        #expect(firstPath === secondPath)

        // Changing the hole invalidates and rebuilds the mask path.
        panel.ringHole = NSRect(x: 4, y: 164, width: 392, height: 30)
        panel.layout()
        let thirdPath = try #require(panel.ringCut.path)
        #expect(thirdPath !== firstPath)
    }

    @Test func promptBarReusesDefaultParagraphStyleAndPreservesCustomSpacing() throws {
        let base = NSFont.systemFont(ofSize: 13)
        let bold = NSFont.boldSystemFont(ofSize: 13)
        let a = PromptBarView.attributedMarked({ "Allow \($0("example.com"))?" }, baseFont: base, emphasizedFont: bold)
        let b = PromptBarView.attributedMarked({ "Open \($0("cmux.com"))?" }, baseFont: base, emphasizedFont: bold)

        let styleA = try #require(a.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let styleB = try #require(b.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(styleA === styleB)
        #expect(styleA.lineSpacing == 3)
        #expect(styleA.paragraphSpacing == 0)

        let custom = PromptBarView.attributedMarked({ "Allow \($0("example.com"))?" }, baseFont: base, emphasizedFont: bold,
                                                    lineSpacing: 5, paragraphSpacing: 4)
        let customStyle = try #require(custom.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(customStyle !== styleA)
        #expect(customStyle.lineSpacing == 5)
        #expect(customStyle.paragraphSpacing == 4)
    }
}
