#if canImport(UIKit)
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

@MainActor
@Suite(.serialized)
struct ConversationHeaderPresentationTests {
    @Test func systemEdgeReservesTheFullHeaderAndCustomSpacing() {
        let controller = makeController(header: .init(transcriptTopSpacing: 24))
        defer { controller.store.stop() }
        controller.additionalSafeAreaInsets.top = 62
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.layoutIfNeeded()
        let headerBottom = controller.header.frame.maxY
        #expect(headerBottom > 62)
        #expect(controller.collectionView.contentInset.top == headerBottom + 24)
        #expect(controller.collectionView.safeAreaInsets.top >= headerBottom + 24)
        if #available(iOS 26.0, *) {
            #expect(!controller.collectionView.topEdgeEffect.isHidden)
        }
    }

    /// A conversation shown under New Message's To: (no header of its own) takes the system's top
    /// edge, in the style New Message's list takes under the same field: iOS 27's automatic one, a
    /// navigation bar's (ConversationComposeViewController.edgeStyle).
    @Test func underAnotherScreensFieldTheTopEdgeIsTheLists() {
        let controller = makeController()
        defer { controller.store.stop() }
        controller.showsHeader = false
        guard #available(iOS 26.0, *) else { return }
        #expect(!controller.collectionView.topEdgeEffect.isHidden)
        #expect(controller.collectionView.topEdgeEffect.style == ConversationComposeViewController.edgeStyle)
        if #available(iOS 27.0, *) { #expect(controller.collectionView.topEdgeEffect.style == .automatic) }
    }

    @Test func normalActionActivatesWithoutTouchDownAndCancelDoesNotInvite() {
        let controller = makeController(header: .init(actionAccessibilityLabel: "Invite"))
        defer { controller.store.stop() }
        var activations = 0
        controller.onHeaderAction = { [weak controller] anchor in
            #expect(anchor === controller?.header.trailingButton)
            activations += 1
        }
        #expect(controller.header.trailingButton.accessibilityLabel == "Invite")
        controller.header.trailingButton.sendActions(for: .touchUpInside)
        #expect(activations == 1)
        controller.setSelecting(true)
        controller.header.trailingButton.sendActions(for: .touchUpInside)
        #expect(!controller.isSelecting)
        #expect(activations == 1)
        controller.header.trailingButton.sendActions(for: .touchUpInside)
        #expect(activations == 2)
    }

    /// The user, 2026-11-10: the top and bottom bars' scroll edge must be the
    /// native one, not a manufactured blur; Aziz, 2026-12-05: every fake scroll
    /// edge replaced by the native one. The conversation draws nothing of its
    /// own: UIKit's soft edge effect, its safe area reaching the header's
    /// bottom, covers the header, and the composer's bottom edge stays native.
    /// With a conversation background too: the transcript is never masked.
    @Test func headerUsesOnlyTheNativeScrollEdgeEffect() {
        let controller = makeController()
        defer { controller.store.stop() }
        // Over a conversation background, where the transcript used to be masked under the header.
        var info = ConversationInfo(id: "demo", title: "Chief", kind: .group, participants: [])
        info.background = ConversationBackground(id: "bg", kind: .color, colors: ["#20304A"], luminance: 0.03)
        controller.store.apply(.conversationChanged(info))
        controller.applyBackground(animated: false)
        #expect(controller.store.background != nil)
        controller.additionalSafeAreaInsets.top = 62
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.layoutIfNeeded()
        #expect(!controller.view.subviews.contains { String(describing: type(of: $0)).contains("Fade") })
        guard #available(iOS 26.0, *) else { return }
        let collection = controller.collectionView
        let headerBottom = controller.header.frame.maxY - collection.frame.minY
        for offset in [-collection.contentInset.top, 100, 400] {
            collection.contentOffset.y = offset
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            #expect(collection.layer.mask == nil)
            #expect(!collection.topEdgeEffect.isHidden)
            #expect(collection.topEdgeEffect.style == .soft)
            #expect(collection.bottomEdgeEffect.style == .soft)
            // The native pocket reaches the header's bottom.
            #expect(collection.safeAreaInsets.top >= headerBottom - 0.5)
        }
    }

    @Test func nameUsesTheHostActionAndDefaultsKeepMessagesSpacing() {
        let controller = makeController()
        defer { controller.store.stop() }
        controller.store.apply(.conversationChanged(.init(id: "demo", title: "Chief", kind: .group, participants: [])))
        var opened = false
        controller.onHeaderInfo = { opened = true }
        controller.header.nameButton.sendActions(for: .touchUpInside)
        #expect(opened)
        #expect(controller.detailsController == nil)
        #expect(controller.options.header.transcriptTopSpacing == nil)
        #expect(controller.collectionView.layer.mask == nil)
    }

    @Test func hostActionRunsBeforeConversationInfoExists() {
        let controller = makeController()
        defer { controller.store.stop() }
        var opened = false
        controller.onHeaderInfo = { opened = true }
        #expect(controller.store.info == nil)
        controller.header.nameButton.sendActions(for: .touchUpInside)
        #expect(opened)
        #expect(controller.detailsController == nil)
    }

    @Test(.timeLimit(.minutes(1))) func hostMaterialCoversReplyCopiesWithoutClippingOrBlurringComposer() async throws {
        do {
            let message = ConversationMessage(id: "reply-root", seq: 1, clientMessageID: nil, senderID: "agent", sentAt: Date(), text: "A long thread")
            let controller = makeController(history: [message])
            defer { controller.store.stop() }
            // Seed through the real newest-page path. Live messages arriving
            // before that page are buffered and cannot open a reply thread.
            let (loaded, continuation) = AsyncStream<Void>.makeStream()
            controller.store.addObserver { change in
                if change == .reset { continuation.yield(()); continuation.finish() }
            }
            controller.store.apply(.connected(
                info: .init(id: "demo", title: "Chief", kind: .group, participants: []),
                meID: "me", lagged: false
            ))
            var pages = loaded.makeAsyncIterator()
            _ = await pages.next()
            try #require(controller.store.hasLoadedNewest)
            try #require(controller.store.message(id: message.id) != nil)
            controller.additionalSafeAreaInsets.top = 62
            controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            controller.view.layoutIfNeeded()
            controller.enterReplyMode(for: message)
            guard let overlay = controller.replyOverlay else {
                Issue.record("Reply thread did not open")
                return
            }
            overlay.contentHeight = 2_000
            controller.composerContainer.frame.origin.y = 450
            controller.layoutReplyOverlay()
            #expect(!overlay.content.clipsToBounds)
            if #available(iOS 26.0, *) {
                let siblings = controller.view.subviews
                let replyIndex = siblings.firstIndex(of: overlay) ?? -1
                let composerIndex = siblings.firstIndex(of: controller.composerContainer) ?? -1
                let headerIndex = siblings.firstIndex(of: controller.header) ?? -1
                #expect(replyIndex >= 0 && replyIndex < composerIndex && composerIndex < headerIndex)
            }
            #expect(overlay.content.frame.minY == controller.header.frame.maxY)
            #expect(overlay.content.contentOffset.y > 0)
            overlay.removeFromSuperview()
        }
    }

    /// A header whose store knows no conversation yet shows no unread count: its leading circle is
    /// the plain one. A fresh header drew an empty pill beside its glyph until `configure` ran
    /// (the Chief tab's root while Chief had not started on the Mac, 2026-12-06).
    @Test func aHeaderWithNoConversationYetShowsNoUnreadPill() {
        let controller = makeController(header: .init(leading: .init(symbol: "line.3.horizontal", accessibilityLabel: "Teams")))
        defer { controller.store.stop() }
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.layoutIfNeeded()
        #expect(controller.store.info == nil)
        // The plain 44 pt circle with its glyph at rest, not the wider capsule a count takes.
        #expect(controller.header.backGlass.frame.width == 44)
        #expect(controller.header.backButton.frame.minX == 2)
    }

    /// The host's placeholder names the header until the store names the conversation; the store's
    /// own info then replaces it.
    @Test func thePlaceholderNamesTheHeaderUntilTheStoreDoes() {
        let me = ConversationParticipant(id: "me", name: "You", initials: "", colorHex: "#8E8E93", isMe: true)
        let chief = ConversationParticipant(id: "chief", name: "Chief", initials: "C", colorHex: "#636366", isMe: false)
        let controller = makeController(header: .init(placeholder: .init(id: "", title: "Chief", kind: .direct, participants: [me, chief])))
        // Its appearance makes it the theme's front conversation: it gives that back, or every
        // conversation that appeared before it in this process (another suite's, between awaits)
        // could no longer change the theme (ChiefConversationHooksTests' bubble colours).
        defer { ConversationThemeOwners.disappeared(controller); controller.store.stop() }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        #expect(controller.store.info == nil)
        #expect(controller.header.nameButton.accessibilityLabel == "Chief")
        controller.store.apply(.conversationChanged(.init(id: "conv", title: "Chief on Mac Studio", kind: .direct, participants: [me, chief])))
        controller.setBackUnreadCount(0)
        #expect(controller.header.nameButton.accessibilityLabel == "Chief on Mac Studio")
    }

    private func makeController(header: ConversationHeaderPresentation = .init(), history: [ConversationMessage] = []) -> ConversationViewController {
        let store = ConversationStore(backend: HeaderBackend(messages: history))
        let controller = ConversationViewController(store: store, options: .init(header: header))
        controller.loadViewIfNeeded()
        return controller
    }
}

private final class HeaderBackend: ConversationBackend, Sendable {
    let messages: [ConversationMessage]
    init(messages: [ConversationMessage]) { self.messages = messages }
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: messages, hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in header tests") }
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
