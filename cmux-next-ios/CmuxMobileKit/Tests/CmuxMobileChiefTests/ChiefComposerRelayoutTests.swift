#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
import CmuxConversationGeometry
@testable import CmuxConversationUI

/// Aziz, 2026-12-06 (T58): "theres also a few occasions where the composer is a tad bit underlapping
/// the keyboard". A draft that wraps to two lines at rest fits on one once the keyboard is up (the
/// field is 16 pt wider then). The composer measures it again inside its own layout pass, and the host
/// shrinks the composer by a line right away. UIKit drops the layout that resize asks for, so the "+"
/// and the field kept the old height's place: a line (22 pt) low, the field's bottom 6 pt under the
/// keyboard, until the next edit laid the composer out again. ChiefComposerCaretUITests' brim-line
/// tests show it with the real keyboard. Here the field widens the way the Apps drawer widens it
/// (`sideInset`), which runs the same measure inside the same layout pass.
@MainActor
@Suite(.serialized)
struct ChiefComposerRelayoutTests {
    @Test func aDraftThatUnwrapsAsTheFieldWidensKeepsTheFieldOnTheComposersBottomEdge() throws {
        let host = Host()
        defer { host.close() }
        let composer = host.controller.composer
        let draft = try #require(host.draft(wrappingAtInset: ComposerBarGeometry.restSideInset, fittingAtInset: 20),
                                 "a draft that wraps at the 28 pt rest insets and fits at 20 pt")
        composer.sideInset = ComposerBarGeometry.restSideInset
        composer.text = draft
        host.controller.view.layoutIfNeeded()
        #expect(abs(composer.fieldHeight - host.fieldHeight(lines: 2)) < 0.5, "two lines at rest")
        host.expectFieldOnBottomEdge("at rest, two lines")

        // Wider, as the keyboard (or the Apps drawer) makes it: one line, in one layout pass.
        composer.sideInset = 20
        host.controller.view.layoutIfNeeded()
        #expect(abs(composer.fieldHeight - host.fieldHeight(lines: 1)) < 0.5, "one line once wider")
        host.expectFieldOnBottomEdge("wider, one line")

        // And back: two lines again, still on the bottom edge.
        composer.sideInset = ComposerBarGeometry.restSideInset
        host.controller.view.layoutIfNeeded()
        #expect(abs(composer.fieldHeight - host.fieldHeight(lines: 2)) < 0.5, "two lines at rest again")
        host.expectFieldOnBottomEdge("narrower again, two lines")
    }

    /// A Conversation on an iPhone 17 Pro Max's 440 x 956 pt screen, in a window.
    @MainActor
    final class Host {
        let controller = ConversationViewController(store: ConversationStore(backend: QuietBackend()))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))

        init() {
            window.rootViewController = controller
            window.isHidden = false
            controller.view.layoutIfNeeded()
        }

        func close() {
            controller.composer.text = ""
            controller.store.stop()
            window.isHidden = true
        }

        func fieldHeight(lines: CGFloat) -> CGFloat {
            ComposerFieldMeasurement.fieldHeight(lines: lines, oneLineHeight: ConversationTheme.composerMinHeight,
                                                 lineHeight: ConversationTheme.lineHeight, leading: ConversationTheme.composerLineLeading)
        }

        /// Lines `text` takes in the composer's text column at side inset `inset`.
        func lines(_ text: String, inset: CGFloat) -> CGFloat {
            let composer = controller.composer
            let row = ComposerBarGeometry.layout(width: composer.bounds.width, fieldBottom: 100, fieldHeight: 40,
                                                 oneLineHeight: ConversationTheme.composerMinHeight, sideInset: inset, scale: 3)
            let width = row.field.width - ComposerBarGeometry.textLeadingInset - ComposerBarGeometry.sendSize.width - 10
            composer.textView.text = text
            let height = composer.textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            return ComposerFieldMeasurement.lineCount(textHeight: height, verticalPadding: ConversationTheme.composerTextPadding,
                                                      lineHeight: ConversationTheme.lineHeight, leading: ConversationTheme.composerLineLeading)
        }

        /// Words, then letters one at a time, until the text wraps at `narrow` and still fits on one
        /// line at `wide`.
        func draft(wrappingAtInset narrow: CGFloat, fittingAtInset wide: CGFloat) -> String? {
            var text = "the states of several menus get reset"
            for _ in 0..<120 {
                if lines(text, inset: narrow) >= 2 { break }
                text += text.count % 6 == 5 ? " " : "x"
            }
            defer { controller.composer.text = "" }
            return lines(text, inset: narrow) == 2 && lines(text, inset: wide) == 1 ? text : nil
        }

        /// The field ends 4 pt above the composer's bottom edge (where the composer ends 12 pt above a
        /// docked keyboard), and the composer ends where its container does.
        func expectFieldOnBottomEdge(_ when: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let composer = controller.composer
            let field = composer.fieldGlass.frame
            #expect(abs(field.maxY - (composer.bounds.height - 4)) < 0.5,
                    "\(when): the field's bottom \(field.maxY) in a composer \(composer.bounds.height) tall, not 4 pt above its bottom edge",
                    sourceLocation: sourceLocation)
            let inWindow = composer.fieldGlass.convert(composer.fieldGlass.bounds, to: window)
            let container = controller.composerContainer.convert(controller.composerContainer.bounds, to: window)
            #expect(abs(inWindow.maxY - (container.maxY - 4)) < 0.5,
                    "\(when): the field's bottom \(inWindow.maxY) on screen, the composer's \(container.maxY)",
                    sourceLocation: sourceLocation)
            #expect(abs(field.height - composer.fieldHeight) < 0.5,
                    "\(when): the field drawn \(field.height) tall for a \(composer.fieldHeight) pt field", sourceLocation: sourceLocation)
        }
    }
}

private final class QuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in relayout tests") }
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
