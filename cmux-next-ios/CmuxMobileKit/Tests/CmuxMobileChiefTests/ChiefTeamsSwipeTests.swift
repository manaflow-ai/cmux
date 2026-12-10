#if os(iOS)
import CmuxConversationUI
import CmuxMobileDesign
import Testing
import UIKit
@testable import CmuxMobileChief

/// Aziz, 2026-12-07: "swiping teams sidebar doesnt work when chief tab is focused". The Chief tab's root
/// shares the rightward swipe with the team drawer (TeamDrawerSwipe): it names its reply swipe as its own
/// rightward drag (so a drag on a message replies, away from the edge), never its scroll pan (the send
/// times, which take only leftward drags), and a Chief pushed on a stack names nothing.
@MainActor
@Suite struct ChiefTeamsSwipeTests {
    func makeContainer(root: Bool) -> (ChiefConversationContainer, ChiefSession) {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        let conversation = ConversationViewController(store: session.store, options: .chief)
        let container = ChiefConversationContainer(conversation: conversation, session: session)
        if root { container.root = ChiefRootChrome(openTeams: {}, menu: { [] }, notice: { nil }) }
        container.loadViewIfNeeded()
        return (container, session)
    }

    func pans(in view: UIView) -> [UIPanGestureRecognizer] {
        (view.gestureRecognizers ?? []).compactMap { $0 as? UIPanGestureRecognizer } + view.subviews.flatMap { pans(in: $0) }
    }

    @Test func theRootNamesItsReplySwipeAndNotItsScroll() throws {
        let (container, session) = makeContainer(root: true)
        defer { session.store.stop() }
        let all = pans(in: container.conversation.view)
        let reply = try #require(all.first { $0.name == "conversation.horizontalPan" })
        #expect(container.takesRightwardDrags(reply), "a drag on a message replies before the drawer opens")
        let scroll = container.conversation.transcriptScrollView.panGestureRecognizer
        #expect(!container.takesRightwardDrags(scroll), "the transcript's scroll (send times) never holds the drawer back")
        #expect(!container.takesRightwardDrags(UIPanGestureRecognizer()), "a pan outside the conversation")
    }

    @Test func aPushedChiefNamesNothing() throws {
        let (container, session) = makeContainer(root: false)
        defer { session.store.stop() }
        let reply = try #require(pans(in: container.conversation.view).first { $0.name == "conversation.horizontalPan" })
        #expect(!container.takesRightwardDrags(reply))
    }
}
#endif
