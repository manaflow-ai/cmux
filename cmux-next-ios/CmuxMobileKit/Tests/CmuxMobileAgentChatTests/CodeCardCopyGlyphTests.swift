#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A code card's copy glyph is its header's size, the language glyph's 13 pt: at 15 pt it stood out
/// of the "</> Swift" line (Aziz, 2026-12-04: "the copy button could benefit from being smaller and
/// having a similar transition as we merged recently"). Copying morphs it to a checkmark and back.
@MainActor
@Suite struct CodeCardCopyGlyphTests {
    private func card() -> (UIWindow, ChatCodeCardView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 300))
        let card = ChatCodeCardView(frame: CGRect(x: 20, y: 20, width: 353, height: 120))
        window.addSubview(card)
        window.isHidden = false
        let code = "monitor.pathUpdateHandler = { path in }"
        card.apply(ChatNativeLayout.Code(
            code: code, language: "swift", symbol: "chevron.left.forwardslash.chevron.right",
            title: NSAttributedString(string: "Swift"), body: NSAttributedString(string: code),
            bodySize: CGSize(width: 320, height: 20), lineCount: 1, capped: false, cardHeight: 120,
            showAll: NSAttributedString()
        ), showAll: {})
        card.layoutIfNeeded()
        return (window, card)
    }

    private func copyButton(_ card: ChatCodeCardView) throws -> UIButton {
        try #require(card.accessibilityElements?.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "Copy code" })
    }

    @Test func theCopyGlyphIsTheHeadersSize() throws {
        let (window, card) = card()
        defer { window.isHidden = true }
        let glyph = try #require(card.copyGlyphImage, "the copy button draws its glyph")
        let headerSize = try #require(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13)))
        let before = try #require(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15)))
        #expect(glyph.size == headerSize.size, "the copy glyph is \(glyph.size), at the header's 13 pt it is \(headerSize.size)")
        #expect(glyph.size.height < before.size.height, "the copy glyph is \(glyph.size), at 15 pt it was \(before.size)")
        #expect(try copyButton(card).bounds.size == CGSize(width: 44, height: 44), "the 44 pt target stays")
    }

    // A morph that never comes back fails here in a minute, not at the job's timeout.
    @Test(.timeLimit(.minutes(3))) func copyingMorphsToACheckmarkAndBack() async throws {
        let (window, card) = card()
        defer { window.isHidden = true }
        let pasteboard = try #require(UIPasteboard(name: UIPasteboard.Name("cmux.test.codeCopy.\(UUID().uuidString)"), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        card.pasteboard = pasteboard
        let copy = try copyButton(card)
        let rest = try #require(card.copyGlyphImage)
        copy.sendActions(for: .touchUpInside)
        #expect(pasteboard.string == "monitor.pathUpdateHandler = { path in }")
        #expect(copy.accessibilityLabel == "Copied")
        let checked = try #require(card.copyGlyphImage)
        #expect(checked !== rest, "the glyph turned into the checkmark")
        #expect(checked.symbolConfiguration == rest.symbolConfiguration, "the checkmark is the glyph's size")
        // The glyph comes back after the 1.5 s hold. The test awaits the morph itself: polled against a
        // 10 s clock, it failed in every full kit run of 2026-12-14; a late main actor now only waits longer.
        let back = try #require(card.copyMorphBack, "copying started the morph back")
        await back.value
        #expect(card.copyMorphBack == nil, "the morph back ran to its end")
        #expect(card.copyGlyphImage !== checked, "the copy glyph came back")
        #expect(copy.accessibilityLabel == "Copy code")
    }
}
#endif
