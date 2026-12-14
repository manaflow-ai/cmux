#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// Aziz, 2026-12-05: "the border is still drawn around the composer bar edges when the text is long
/// enough". Glass inside a scroll edge element container (`UIScrollEdgeElementContainerInteraction`)
/// takes the edge's own glass style, and on iOS 26 that style turns a field taller than about 70 pt
/// into a lighter material with a bright rim on every side (ComposerTallRimUITests reads the pixels on
/// iOS 26.5). On iOS 26 the transcript's and New Message's bottom edges follow the composer through a
/// shelf behind its glass (`BottomEdgeShelf`): one container, shown whenever the composer is, over the
/// plus and the field at every height, and never holding the composer's glass. iOS 27 draws that
/// glass regular in a container too, and there the composer's host is the container, as before the
/// shelf (`BottomEdgeShelf.isNeeded`).
@MainActor
@Suite(.serialized)
struct ComposerGlassScrollEdgeTests {
    @Test func theConversationsBottomEdgeLeavesTheComposerGlassOut() {
        guard #available(iOS 26.0, *) else { return }
        let controller = ConversationViewController(store: ConversationStore(backend: QuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        Self.expectShelf(controller.composer, scrollView: controller.collectionView, in: window, layout: controller.view)
    }

    @Test func newMessagesBottomEdgeLeavesTheComposerGlassOut() {
        guard #available(iOS 26.0, *) else { return }
        let compose = NewMessageScrollEdgeTests.sheet(chiefs: 24)
        let window = NewMessageScrollEdgeTests.show(compose)
        defer { window.isHidden = true }
        Self.expectShelf(compose.composer, scrollView: compose.suggestionsTable, in: window, layout: compose.view)
    }

    /// One bottom edge container serves `scrollView`. iOS 26: the composer's shelf, which holds none of
    /// its glass, is shown, holds an element and covers the field. It stays so with voice off (the
    /// microphone hidden) and no draft (the send button clear), and over a six-line draft. iOS 27: the
    /// view holding the composer, with no shelf.
    @available(iOS 26.0, *)
    static func expectShelf(_ composer: ConversationComposerView, scrollView: UIScrollView, in window: UIWindow, layout: UIView) {
        composer.micButton.isHidden = true
        composer.text = ""
        layout.layoutIfNeeded()
        for draft in ["", "one", (1...6).map { "line \($0)" }.joined(separator: "\n")] {
            composer.text = draft
            layout.setNeedsLayout()
            layout.layoutIfNeeded()
            composer.layoutIfNeeded()
            let containers = bottomContainers(in: window, serving: scrollView)
            let names = containers.map { NSStringFromClass(type(of: $0)) }
            if #available(iOS 27.0, *) {
                #expect(containers.count == 1, "one bottom edge container, the composer's host: \(names)")
                #expect(containers.first === composer.superview, "\(names)")
                #expect(composer.edgeShelf == nil)
                continue
            }
            #expect(containers.count == 1, "one bottom edge container, the composer's shelf: \(names)")
            guard let shelf = containers.first else { continue }
            #expect(NSStringFromClass(type(of: shelf)).hasSuffix(".BottomEdgeShelf"), "\(names)")
            #expect(!composer.isDescendant(of: shelf), "the shelf holds the composer: its glass takes the edge's glass style")
            #expect(!composer.fieldGlass.isDescendant(of: shelf))
            #expect(!shelf.isHidden && shelf.alpha == 1, "draft \(draft.count) chars: the shelf shows with the composer")
            #expect(shelf.subviews.contains { !$0.isHidden && $0.frame.height > 0 }, "the shelf holds an element")
            let field = composer.fieldGlass.convert(composer.fieldGlass.bounds, to: window)
            let covered = shelf.convert(shelf.bounds, to: window)
            #expect(covered.insetBy(dx: -0.5, dy: -0.5).contains(field),
                    "draft \(draft.count) chars: the shelf \(covered) covers the field \(field)")
        }
        composer.text = ""
    }

    /// Every view under `root` carrying a bottom scroll edge element container for `scrollView`.
    @available(iOS 26.0, *)
    static func bottomContainers(in root: UIView, serving scrollView: UIScrollView) -> [UIView] {
        var found: [UIView] = []
        func walk(_ view: UIView) {
            let serves = view.interactions.contains { interaction in
                guard let edge = interaction as? UIScrollEdgeElementContainerInteraction else { return false }
                return edge.edge == .bottom && edge.scrollView === scrollView
            }
            if serves { found.append(view) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }
}

private final class QuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in edge tests") }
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
