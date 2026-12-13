#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
import CmuxConversationGeometry
@testable import CmuxConversationUI

/// A bug report, 2026-12-12: "the text doesn't appear in the second line once the first line is
/// full." Chief's text view ran with scrolling off, and UIKit then sizes its text container to its
/// frame: a line the frame cannot hold yet is not laid out at all. Typing that wraps lays the draft
/// out before the field grows a line, so the new line had no place in the container; on iOS 26
/// (with a video card on the field) it stayed undrawn, caret and all, after the field grew.
/// Scrolling now stays on at every height: the container is as tall as the text, every line is
/// laid out whatever the frame is, and a draft that fits is held at its top.
/// ChiefComposerSecondLineUITests checks the pixels with the real keyboard.
@MainActor
@Suite(.serialized)
struct ChiefComposerSecondLineTests {
    static let twoLines = "launch an agent to perfect the transition animation for every screen"

    /// The frame still one line tall, as it is between the keystroke that wraps and the new height:
    /// the second line is laid out (in the container), only out of view until the field grows.
    @Test func aLineTheFrameCannotHoldYetIsStillLaidOut() throws {
        let host = Host()
        defer { host.close() }
        let textView = host.controller.composer.textView
        let oneLine = textView.frame
        textView.text = Self.twoLines
        textView.frame = oneLine
        textView.layoutIfNeeded()
        let manager = textView.layoutManager
        let laidOut = manager.glyphRange(for: textView.textContainer)
        #expect(NSMaxRange(laidOut) == manager.numberOfGlyphs,
                "\(NSMaxRange(laidOut)) of \(manager.numberOfGlyphs) glyphs laid out in a \(textView.textContainer.size.height) pt container")
        #expect(textView.textContainer.size.height >= manager.usedRect(for: textView.textContainer).height)
    }

    /// Typed a letter at a time past the wrap, with and without a card on the field: once the field
    /// has grown, every line is laid out and inside the text view's visible bounds.
    @Test(arguments: [false, true])
    func everyLineShowsOnceTheFieldGrows(attachment: Bool) throws {
        let host = Host()
        defer { host.close() }
        let composer = host.controller.composer
        let textView = composer.textView
        if attachment { composer.addAttachment(Self.card()) }
        host.settle()
        var wrapped = false
        for character in Self.twoLines {
            textView.insertText(String(character))
            host.settle()
            let lines = Self.lines(textView)
            guard lines.count >= 2 else { continue }
            wrapped = true
            let visible = CGRect(origin: textView.contentOffset, size: textView.bounds.size)
            for (index, line) in lines.enumerated() {
                #expect(visible.insetBy(dx: 0, dy: -1).contains(line),
                        "line \(index + 1) \(line) outside \(visible) after \"\(textView.text ?? "")\" (card: \(attachment))")
            }
            #expect(textView.contentOffset.y == -textView.adjustedContentInset.top, "a draft that fits stays at its top")
        }
        #expect(wrapped, "the draft wrapped")
    }

    /// Past the tallest field the draft scrolls inside it, and the caret line stays in view.
    @Test func aDraftTallerThanTheFieldKeepsTheCaretLineInView() throws {
        let host = Host()
        defer { host.close() }
        let composer = host.controller.composer
        let textView = composer.textView
        // Taller than the window: past the tallest field the host allows (it sets
        // `maximumFieldHeight` from the space above the composer on every layout).
        for line in 1...60 {
            textView.insertText(line == 1 ? "line 1" : "\nline \(line)")
            host.settle()
        }
        #expect(composer.fieldHeight == composer.maximumFieldHeight, "the field stops at its tallest")
        #expect(textView.contentSize.height > textView.bounds.height + 0.5, "the draft scrolls inside the field")
        let caret = textView.caretRect(for: textView.endOfDocument)
        let visible = CGRect(origin: textView.contentOffset, size: textView.bounds.size)
        #expect(caret.minY >= visible.minY - 2 && caret.maxY <= visible.maxY + 2, "caret \(caret) in \(visible)")
    }

    // MARK: Helpers

    static func card() -> ComposerAttachment {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 120)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 120))
        }
        return ComposerAttachment(image: image, data: image.pngData() ?? Data(), mimeType: "image/png")
    }

    /// Each laid-out line's rect in the text view's content.
    static func lines(_ textView: UITextView) -> [CGRect] {
        let manager = textView.layoutManager
        var rects: [CGRect] = []
        let glyphs = manager.glyphRange(for: textView.textContainer)
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
            rects.append(used.offsetBy(dx: textView.textContainerInset.left, dy: textView.textContainerInset.top))
        }
        return rects
    }

    /// Chief's conversation in an iPhone 17 Pro Max window (440 x 956 pt), its composer focused.
    @MainActor
    final class Host {
        let controller = ConversationViewController(store: ConversationStore(backend: SecondLineQuietBackend()))
        let window: UIWindow

        init() {
            let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
            window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
            window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            controller.composer.textView.becomeFirstResponder()
            settle()
        }

        func settle() {
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        func close() {
            controller.composer.text = ""
            controller.store.stop()
            window.isHidden = true
        }
    }
}

private final class SecondLineQuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in second-line tests") }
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
