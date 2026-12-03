#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The draft's claim on a drag (`ChatComposerTextView.isScrollingDraft`) is app-wide, so a field
/// that leaves the window while a finger is on its scrolled long draft gives it back: no touch end
/// may ever reach it, and a stuck claim would keep swipe-down from lowering the keyboard.
@MainActor
@Suite(.serialized) struct ChatDraftClaimLifetimeTests {
    @Test func aFieldLeavingTheWindowMidScrollGivesTheDragBack() throws {
        defer { ChatComposerTextView.isScrollingDraft = false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let field = ChatComposerTextView()
        field.frame = CGRect(x: 0, y: 0, width: 300, height: 100)
        window.addSubview(field)
        field.text = (1...40).map { "Line \($0) of a long draft" }.joined(separator: "\n")
        field.layoutIfNeeded()
        try #require(field.contentSize.height > field.bounds.height + 40, "the draft is taller than its field")
        field.contentOffset.y = 80
        field.touchLanded()
        try #require(ChatComposerTextView.isScrollingDraft, "the scrolled long draft owns the drag")

        field.removeFromSuperview()
        #expect(!ChatComposerTextView.isScrollingDraft)
    }

    @Test func aFieldThatDidNotClaimLeavesAnotherFieldsClaim() {
        defer { ChatComposerTextView.isScrollingDraft = false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let field = ChatComposerTextView()
        window.addSubview(field)
        ChatComposerTextView.isScrollingDraft = true // another composer's touch
        field.removeFromSuperview()
        #expect(ChatComposerTextView.isScrollingDraft)
    }
}
#endif
