#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileDesign

/// Every composer types on TextKit 1 with noncontiguous layout (#55003): a key in a long
/// one-paragraph draft lays out and draws only the lines it changes, where TextKit 2 laid out
/// and drew the whole paragraph per key. Its measuring probe uses the same text system, so the
/// line height it measures is the field's own.
@MainActor
@Suite struct ComposerTextKitTests {
    @Test(arguments: [ComposerReturnStyle.chat, .terminal, .message])
    func theComposerIsOnTextKit1WithNoncontiguousLayout(style: ComposerReturnStyle) {
        let view = ComposerReturnTextView(policy: ComposerReturnPolicy(style: style, maxLines: 8))
        // Read first: asking a TextKit 2 view for its layout manager switches it to TextKit 1.
        #expect(view.textLayoutManager == nil)
        #expect(view.layoutManager.allowsNonContiguousLayout)
        #expect(view.textContainer.widthTracksTextView)
    }

    @Test func theStorageOutlivesItsInitializer() {
        let view = ComposerReturnTextView(policy: ComposerReturnPolicy(style: .chat, maxLines: 8))
        view.text = String(repeating: "word ", count: 2_000)
        #expect(view.textStorage.length == 10_000)
        #expect(view.layoutManager.textStorage === view.textStorage)
    }

    @Test func aLongDraftStillReportsItsWholeHeight() {
        let view = ComposerReturnTextView(policy: ComposerReturnPolicy(style: .chat, maxLines: 8))
        view.font = .preferredFont(forTextStyle: .body)
        view.text = "One line"
        let one = view.contentHeight(width: 300)
        view.text = String(repeating: "A long one-paragraph draft with no line break. ", count: 40)
        let long = view.contentHeight(width: 300)
        #expect(long > one * 20, "a 1,880-character paragraph at 300 pt: \(long) against one line's \(one)")
    }
}
#endif
