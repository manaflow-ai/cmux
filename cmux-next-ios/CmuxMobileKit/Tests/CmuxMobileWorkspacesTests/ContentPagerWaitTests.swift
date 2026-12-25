#if os(iOS)
@testable import CmuxTabsKit
import Testing
import UIKit

/// Aziz, 2026-12-19: "terminal page swipe only works with the terminal surface itself." The page
/// swipe (TabsKit `ContentPager`) waits for every UIKit pan between the finger and the screen to
/// fail. Under a terminal's composer two of them never fail while one finger is down: the text
/// view's two-finger selection pan, and a SwiftUI scroll view's pan, which the hosting view holds
/// rather than the scroll view. The swipe began only at the lift, too late to move the page. These
/// are the rules that let it begin there; ContentPagingUITests (`terminalDock`) swipes it.
@MainActor
@Suite struct ContentPagerWaitTests {
    /// The screen, a view under the finger, and the view a recognizer sits on (between them).
    private func tree() -> (host: UIView, holder: UIView, touched: UIView) {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let holder = UIView(frame: host.bounds)
        let touched = UIView(frame: CGRect(x: 0, y: 700, width: 400, height: 50))
        host.addSubview(holder)
        holder.addSubview(touched)
        return (host, holder, touched)
    }

    /// A one-finger pan of the page's own under the finger (a full-screen app's sideways pan, a
    /// selection handle) still decides first.
    @Test func waitsForAOneFingerPanUnderTheFinger() {
        let (host, holder, touched) = tree()
        let pan = UIPanGestureRecognizer()
        holder.addGestureRecognizer(pan)
        #expect(ContentPager.waits(for: pan, touchedView: touched, host: host, fingers: 1))
    }

    /// A pan that needs two fingers (UITextView's text selection pan) never takes a one-finger
    /// swipe and stays undecided until the finger lifts: the swipe does not wait for it.
    @Test func doesNotWaitForAPanThatNeedsMoreFingers() {
        let (host, holder, touched) = tree()
        let pan = UIPanGestureRecognizer()
        pan.minimumNumberOfTouches = 2
        holder.addGestureRecognizer(pan)
        #expect(!ContentPager.waits(for: pan, touchedView: touched, host: host, fingers: 1))
    }

    /// A scroll view's own pan held by a view around it (SwiftUI moves a hosted scroll view's pan
    /// to its hosting view) is the scroll view's: the swipe does not wait for it to fail. It is
    /// judged by where the scroll view can scroll, as a pan on the scroll view itself is.
    @Test func aScrollViewsPanOnItsHostingViewIsTheScrollViews() {
        let (host, holder, _) = tree()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 700, width: 400, height: 50))
        holder.addSubview(scroll)
        let touched = UIView(frame: scroll.bounds)
        scroll.addSubview(touched)
        holder.addGestureRecognizer(scroll.panGestureRecognizer)
        #expect(scroll.panGestureRecognizer.view === holder)
        #expect(!ContentPager.waits(for: scroll.panGestureRecognizer, touchedView: touched, host: host, fingers: 1))
        // Nothing to scroll sideways: the swipe takes the drag.
        scroll.contentSize = CGSize(width: 400, height: 200)
        #expect(!ContentPager.scrollerWaits(scroll.panGestureRecognizer, touchedView: touched, host: host))
        // Wider than its frame: the scroll view waits for the swipe, which fails where it can scroll.
        scroll.contentSize = CGSize(width: 1200, height: 50)
        #expect(ContentPager.scrollerWaits(scroll.panGestureRecognizer, touchedView: touched, host: host))
    }
}
#endif
