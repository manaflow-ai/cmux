#if canImport(UIKit)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// Aziz, 2026-12-05: "the border is still drawn around the composer bar edges when the text is long
/// enough". Glass inside a scroll edge element container (`UIScrollEdgeElementContainerInteraction`)
/// takes the edge's own glass style, and on iOS 26 that style turns a field taller than about 70 pt
/// into a lighter material with a bright rim on every side (ComposerTallRimUITests reads the pixels on
/// iOS 26.5). The transcript's and New Message's bottom edges keep following the composer, through its
/// send and mic controls; no container sits on the composer or on a view that holds it, so the field
/// and the plus circle keep the regular glass at every height.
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
        Self.expectGlassOutsideTheEdge(controller.composer, scrollView: controller.collectionView, in: window)
    }

    @Test func newMessagesBottomEdgeLeavesTheComposerGlassOut() {
        guard #available(iOS 26.0, *) else { return }
        let compose = NewMessageScrollEdgeTests.sheet(chiefs: 24)
        let window = NewMessageScrollEdgeTests.show(compose)
        defer { window.isHidden = true }
        Self.expectGlassOutsideTheEdge(compose.composer, scrollView: compose.suggestionsTable, in: window)
    }

    /// The bottom edge containers serving `scrollView` are the composer's send and mic controls, and
    /// none holds the composer (the view holding its plus and field glass).
    @available(iOS 26.0, *)
    static func expectGlassOutsideTheEdge(_ composer: ConversationComposerView, scrollView: UIScrollView, in window: UIWindow) {
        let containers = bottomContainers(in: window, serving: scrollView)
        let names = containers.map { NSStringFromClass(type(of: $0)) }
        #expect(containers.count == 2, "the send and mic controls are the bottom edge's elements: \(names)")
        #expect(containers.contains { $0 === composer.sendButton }, "\(names)")
        #expect(containers.contains { $0 === composer.micButton }, "\(names)")
        for container in containers {
            #expect(!composer.isDescendant(of: container),
                    "\(NSStringFromClass(type(of: container))) holds the composer: its glass takes the edge's glass style")
            #expect(!composer.fieldGlass.isDescendant(of: container))
        }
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
