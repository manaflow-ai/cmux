#if os(iOS)
import CmuxConversationUI
import Testing
import UIKit
@testable import CmuxMobileChief

/// Chief's bar under the header takes room only while it shows something. Under the navigation
/// bar the Chief screen keeps since 2026-12-10, the bar's SwiftUI host measured its own top safe
/// area (the status bar and the navigation bar, 116 pt on an iPhone 17 Pro) as its height while
/// it showed nothing: the transcript started 124 pt lower, and an empty strip that tall under the
/// header took every touch that began in it, so a drag from there scrolled nothing.
@MainActor
@Suite struct ChiefQuestionBarRoomTests {
    /// A Chief screen on a navigation stack in a window, with a bar's worth of safe area over
    /// it whatever this host's own bars are, laid out once as the app lays it out.
    func makeScreen() -> (ChiefConversationContainer, ChiefSession, UIWindow) {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        let conversation = ConversationViewController(store: session.store, options: .chief)
        let container = ChiefConversationContainer(conversation: conversation, session: session)
        let navigation = UINavigationController(rootViewController: container)
        navigation.additionalSafeAreaInsets.top = 60
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        return (container, session, window)
    }

    @Test func aBarThatShowsNothingTakesNoRoomUnderANavigationBar() {
        let (container, session, window) = makeScreen()
        defer {
            window.isHidden = true
            session.store.stop()
        }
        #expect(container.view.safeAreaInsets.top >= 60, "the screen is under a bar")
        #expect(ChiefQuestionBar.displayed(session.barItem) == nil, "nothing for the bar to show")
        #expect(container.questionBar.view.frame.height == 0, "a bar that shows nothing has a frame over the transcript")
        #expect(container.conversation.headerAccessoryRoom == 0, "the transcript keeps room for a bar that shows nothing")
        #expect(container.slashCeilingBelowQuestionBar == 0)
    }

    /// The height the screen gives the bar is the bar's own, wherever its host is when it is
    /// asked: at the top of the screen, under the status bar and the navigation bar, the host has
    /// that much top safe area, and none of it is the bar's.
    @Test func theBarsHeightDoesNotCountTheSafeAreaOverIt() {
        let (container, session, window) = makeScreen()
        defer {
            window.isHidden = true
            session.store.stop()
        }
        let bar = container.questionBar
        bar.view.frame = CGRect(x: 0, y: 0, width: 402, height: 200)
        bar.view.setNeedsLayout()
        bar.view.layoutIfNeeded()
        #expect(bar.view.safeAreaInsets.top >= 60, "the bar's host is under the bars")
        let fits = bar.sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude))
        #expect(fits.height == 0, "a bar that shows nothing measured \(fits.height) pt under \(bar.view.safeAreaInsets.top) pt of safe area")
    }
}
#endif
