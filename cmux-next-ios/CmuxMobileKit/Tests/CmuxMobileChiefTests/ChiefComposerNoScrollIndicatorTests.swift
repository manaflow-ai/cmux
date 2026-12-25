#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// T129 (Aziz, 2026-12-19, a screenshot of the Chief tab, keyboard up, composer empty): a thin grey
/// scroll bar ran down the field's right edge, and "there shouldn't [be] a scroll indicator in the
/// text input of the composer bar in chief". Chief's text view turned its vertical indicator on
/// whenever its text measured taller than the view (`layoutSubviews`), and an empty field did by
/// 0.8 pt at the Medium text size. No composer shows one now, at any height: the text view is
/// `ComposerScrollingTextView`, whose indicator switches read false and ignore a later `true`.
///
/// Chief's conversation and New Message both draw `ConversationComposerView`; the message edit field
/// is `MessageEditOverlay`'s. The agent chat's and terminal's are checked in their own targets
/// (`ChatComposerNoScrollIndicatorTests`, `TerminalComposerNoScrollIndicatorTests`).
/// ComposerNoScrollIndicatorUITests saves the frames.
@MainActor
@Suite(.serialized)
struct ChiefComposerNoScrollIndicatorTests {
    /// The Chief tab's composer, empty, before and after it takes focus, at every text size: no
    /// indicator. At Medium the empty field's text measures 40.0 pt in a 39.19 pt view (TextKit lays
    /// the line out at a whole 20 pt; the field is sized from the font's 19.19 pt line height), so
    /// the text view counted itself overflowing and turned the vertical indicator on: the bar in
    /// Aziz's screenshot.
    @Test func theEmptyChiefComposerShowsNoIndicatorFocusedOrNot() throws {
        let host = Host(focus: false)
        defer { host.close() }
        let textView = host.controller.composer.textView
        Self.expectNoIndicator(textView, "empty, not focused")
        textView.becomeFirstResponder()
        host.settle()
        for size in ConversationTextSize.allCases {
            host.controller.textSize = size
            host.settle()
            Self.expectNoIndicator(textView, "empty, focused, \(size)")
        }
        host.controller.textSize = nil
    }

    /// Lines typed one at a time into Chief's composer until the draft is taller than the tallest
    /// field (at least ten), so the field grows to its tallest and then scrolls inside it: no
    /// indicator at any step, at the bottom, or scrolled back to the top.
    @Test func tenLinesAtTheTallestFieldShowNoIndicator() throws {
        let host = Host(focus: true)
        defer { host.close() }
        let composer = host.controller.composer
        let textView = composer.textView
        var line = 0
        while line < 10 || (!composer.textOverflows && line < 80) {
            line += 1
            textView.insertText(line == 1 ? "line \(line)" : "\nline \(line)")
            host.settle()
            Self.expectNoIndicator(textView, "after line \(line)")
        }
        #expect(composer.textOverflows, "\(line) lines scroll inside the tallest field (\(composer.maximumFieldHeight) pt)")
        textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
        host.settle()
        Self.expectNoIndicator(textView, "\(line) lines, scrolled to the top")
    }

    /// The bare composer view, as New Message lays it out under its recipient row.
    @Test func theNewMessageComposerShowsNoIndicator() throws {
        let window = Self.window()
        defer { window.isHidden = true }
        let composer = ConversationComposerView()
        composer.frame = CGRect(x: 0, y: 600, width: 440, height: 300)
        window.addSubview(composer)
        composer.maximumFieldHeight = ConversationTheme.composerMinHeight + 4 * ConversationTheme.lineHeight
        composer.layoutIfNeeded()
        Self.expectNoIndicator(composer.textView, "New Message, empty")
        composer.textView.becomeFirstResponder()
        composer.textView.insertText((1...10).map { "line \($0)" }.joined(separator: "\n"))
        composer.layoutIfNeeded()
        #expect(composer.textOverflows, "ten lines scroll inside a five-line field")
        Self.expectNoIndicator(composer.textView, "New Message, ten lines")
        composer.textView.resignFirstResponder()
    }

    /// Editing a sent message: the field grows to its tallest and then scrolls.
    @Test func theMessageEditFieldShowsNoIndicator() throws {
        let window = Self.window()
        defer { window.isHidden = true }
        let overlay = MessageEditOverlay(text: (1...30).map { "line \($0)" }.joined(separator: "\n"))
        overlay.frame = window.bounds
        window.addSubview(overlay)
        overlay.layoutIfNeeded()
        overlay.textViewDidChange(overlay.textView)
        overlay.layoutIfNeeded()
        #expect(overlay.textView.isScrollEnabled, "thirty lines scroll in the edit field")
        Self.expectNoIndicator(overlay.textView, "edit field, thirty lines")
    }

    // MARK: Helpers

    /// Neither indicator is on, and turning one on is ignored (nothing can bring it back).
    static func expectNoIndicator(_ textView: UITextView, _ state: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let measured = "content \(textView.contentSize.height) pt in a \(textView.bounds.height) pt view"
        #expect(!textView.showsVerticalScrollIndicator, "vertical indicator on: \(state) (\(measured))", sourceLocation: sourceLocation)
        #expect(!textView.showsHorizontalScrollIndicator, "horizontal indicator on: \(state)", sourceLocation: sourceLocation)
        let vertical = textView.showsVerticalScrollIndicator, horizontal = textView.showsHorizontalScrollIndicator
        textView.showsVerticalScrollIndicator = true
        textView.showsHorizontalScrollIndicator = true
        #expect(!textView.showsVerticalScrollIndicator && !textView.showsHorizontalScrollIndicator,
                "an indicator turned on stays on: \(state)", sourceLocation: sourceLocation)
        textView.showsVerticalScrollIndicator = vertical
        textView.showsHorizontalScrollIndicator = horizontal
    }

    static func window() -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
        window.makeKeyAndVisible()
        return window
    }

    /// Chief's conversation in an iPhone 17 Pro Max window (440 x 956 pt).
    @MainActor
    final class Host {
        let controller = ConversationViewController(store: ConversationStore(backend: NoIndicatorQuietBackend()))
        let window = ChiefComposerNoScrollIndicatorTests.window()

        init(focus: Bool) {
            window.rootViewController = controller
            controller.view.layoutIfNeeded()
            if focus { controller.composer.textView.becomeFirstResponder() }
            settle()
        }

        func settle() {
            controller.view.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        func close() {
            controller.composer.textView.resignFirstResponder()
            controller.composer.text = ""
            controller.store.stop()
            window.isHidden = true
        }
    }
}

private final class NoIndicatorQuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in indicator tests") }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw unsupported }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw unsupported }
    func close() {}
}
#endif
