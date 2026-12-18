#if os(iOS)
import CmuxMobileDesign
import Testing

/// The Mac transcript's shared row roles stay stable for both the SwiftUI and UIKit paths.
@Suite struct ChatPresentationTests {
    @Test func standardChatTokensMatchMacRowGrammar() {
        let p = CmuxMobileChatPresentation.standard
        #expect(p.proseFontSize == 14)
        #expect(p.proseLineHeight == 20)
        #expect(p.activityFontSize == 13)
        #expect(p.rowPitch == 32)
        #expect(p.iconSlot == 16)
        #expect(p.toolOutputVisibleLines == 8)
        #expect(p.toolOutputLineHeight == 19)
        #expect(p.codeFontSize == 13)
        #expect(p.messagePreviewVisibleLines == 8)
        #expect(p.userBubblePaddingVertical == 9)
        #expect(p.userBubblePaddingHorizontal == 12)
        #expect(p.userBubbleRadius == 16)
    }

    @Test func previewsShareMacFirstLineRules() {
        #expect(CmuxMobileChatPresentation.thoughtPreview("## Plan\n\n*ship* it") == "Plan")
        #expect(CmuxMobileChatPresentation.thoughtPreview("I am now reviewing the next chunk of reasoning: \"use the cache\"") == "use the cache")
        #expect(CmuxMobileChatPresentation.messagePreview("\n> **Done**\nMore") == "Done")
    }
}
#endif
