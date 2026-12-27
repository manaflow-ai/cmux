#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileShareUI
import Testing
@testable import CmuxMobileWorkspaces

/// The Share extension's composer card is the Workspaces list's inline composer, open (Aziz,
/// 2026-12-21: "the exact same UX used as the inline composer"). The extension can't link the
/// app's modules, so it keeps its own copy of the measures and file kinds: this pins them together.
@MainActor @Suite struct ShareComposerParityTests {
    @Test func cardMeasuresMatchTheInlineComposer() {
        #expect(ShareComposerMetrics.cardRadius == InlineTaskComposer.cardRadius)
        #expect(ShareComposerMetrics.openSideMargin == InlineTaskComposer.openSideMargin)
        #expect(ShareComposerMetrics.maxOpenWidth == InlineTaskComposer.maxOpenWidth)
        #expect(ShareComposerMetrics.maxLines == InlineTaskComposer.maxLines)
        #expect(ShareComposerMetrics.sendCircle == InlineTaskComposer.sendCircle)
        #expect(ShareComposerMetrics.target == InlineTaskComposer.target)
        #expect(ShareComposerMetrics.photoSide == InlineComposerAttachmentStrip.photoSide)
        #expect(ShareComposerMetrics.attachmentCorner == InlineComposerAttachmentStrip.corner)
        #expect(ShareComposerMetrics.fileChipHeight == ComposerFileChip.height)
        #expect(ShareComposerMetrics.attachmentCorner == ComposerFileChip.corner)
    }

    @Test func fileKindsMatchTheChatComposer() {
        for name in ["report.pdf", "clip.MOV", "a.mp4", "shot.png", "data.csv", "logs.tar", "main.swift", "README.md",
                     "notes.txt", "blob.bin", "noext", "deck.key"] {
            let chat = ComposerFileKind(name: name)
            let share = ShareFileKind(name: name)
            #expect(share.label == chat.label, "\(name)")
            #expect(share.symbol == chat.symbol, "\(name)")
        }
    }
}
#endif
