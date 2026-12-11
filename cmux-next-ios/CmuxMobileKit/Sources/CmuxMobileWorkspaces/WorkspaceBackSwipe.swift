#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit
import WebKit

/// A workspace's back swipe to the Workspaces list, by `EdgeBackSwipe`'s rule: from the leading
/// edge strip only, winning there over every drag of the tab's page, and a web page with history
/// walking its history instead (design/gesture-matrix.md, "Left edge").
///
/// SwiftUI turns the navigation controller's back swipes off while the bar is hidden. A workspace
/// hides the bar (TabsKit draws its own chrome) but must still swipe back like any pushed screen:
/// this turns both pops back on every time SwiftUI could have reset them (appear and layout) and
/// is their delegate while the workspace is the screen on top. It hands them back to their own
/// delegates when the workspace leaves (a pop, a page pushed over it), as Chief does.
struct WorkspaceBackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.take() }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private struct WeakDelegate { weak var value: UIGestureRecognizerDelegate? }

        /// The pops this controller is the delegate of.
        private var pops: [UIGestureRecognizer] = []
        /// Each pop's own delegate, given back when the workspace leaves.
        private var previousDelegates: [ObjectIdentifier: WeakDelegate] = [:]
        /// The touch the back swipe is tracking (it went down in the strip), and where, in window
        /// coordinates: the content pop is asked to begin only once the finger has travelled.
        private weak var stripTouch: UITouch?
        private var touchDown: CGPoint?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            take()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            take()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            handBack()
        }

        /// The workspace's screen, while it is the navigation's top screen.
        private var page: UIView? {
            guard let top = navigationController?.topViewController?.view, view.isDescendant(of: top) else { return nil }
            return top
        }

        /// There is a screen to go back to, and no push or pop is running.
        private var canPop: Bool {
            guard let navigation = navigationController else { return false }
            return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
        }

        private var rightToLeft: Bool { view.effectiveUserInterfaceLayoutDirection == .rightToLeft }

        /// The workspace screen on top of its stack (`WorkspaceLeave`).
        fileprivate(set) static weak var top: Controller?

        /// `devswitch.shell.backRoute` `direct`: pops this workspace's screen now, as the back
        /// swipe does. False when it is not the top screen right over the list, or a push or pop
        /// is running.
        func popDirect() -> Bool {
            guard page != nil, canPop, let navigation = navigationController, navigation.viewControllers.count == 2 else { return false }
            WorkspaceLeave.willPop?()
            navigation.popViewController(animated: true)
            return true
        }

        func take() {
            guard let navigation = navigationController, page != nil else { return }
            Self.top = self
            var recognizers: [UIGestureRecognizer] = []
            if let pop = navigation.interactivePopGestureRecognizer { recognizers.append(pop) }
            if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer { recognizers.append(content) }
            for recognizer in recognizers {
                if recognizer.delegate !== self {
                    // A workspace shown in another's place takes over from the old one: keep the
                    // navigation's own delegate, never the outgoing workspace's controller.
                    let id = ObjectIdentifier(recognizer)
                    if let outgoing = recognizer.delegate as? Controller {
                        previousDelegates[id] = outgoing.previousDelegates[id]
                    } else {
                        previousDelegates[id] = WeakDelegate(value: recognizer.delegate)
                    }
                }
                recognizer.isEnabled = true
                recognizer.delegate = self
                #if DEBUG
                EdgeSwipeProbe.watch(recognizer)
                #endif
            }
            pops = recognizers
            #if DEBUG
            EdgeSwipeProbe.install(in: view.window)
            #endif
        }

        private func handBack() {
            for recognizer in pops where recognizer.delegate === self {
                recognizer.delegate = previousDelegates[ObjectIdentifier(recognizer)]?.value
            }
            pops = []
            stripTouch = nil
            touchDown = nil
            if Self.top === self { Self.top = nil }
        }

        private func isPop(_ recognizer: UIGestureRecognizer) -> Bool { pops.contains { $0 === recognizer } }

        /// Judged where the finger goes down: the back swipe tracks only a touch in the strip, so a
        /// rightward drag anywhere else is the page's from its first point, with nothing waiting.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isPop(recognizer) else { return true }
            guard page != nil, let window = view.window else { return canPop }
            let point = touch.location(in: window)
            let owner = EdgeBackSwipe.owner(
                touchDownX: point.x, width: window.bounds.width, rightToLeft: rightToLeft, canPop: canPop,
                // Not from the terminal's key bar (R4-1): its keys scroll and its joystick drags sideways.
                excluded: NavigationPopExclusion.shared.excludes(point, in: window),
                webPageHasHistory: { Self.webPageWalksHistory(at: point, in: window) }
            )
            if owner == .back {
                stripTouch = touch
                touchDown = point
            } else if stripTouch !== touch {
                stripTouch = nil
                touchDown = nil
            }
            return owner == .back
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard isPop(recognizer) else { return true }
            guard canPop else { return false }
            guard page != nil, let window = view.window else { return true }
            let start = stripTouch == nil ? nil : touchDown
            guard EdgeBackSwipe.shouldBegin(touchDown: start, location: recognizer.location(in: window),
                                            width: window.bounds.width, rightToLeft: rightToLeft) else { return false }
            // A pop asked without a touch seen in the strip: never from the key bar either.
            return start != nil || !NavigationPopExclusion.shared.excludes(
                NavigationPopExclusion.startPoint(of: recognizer, in: window), in: window)
        }

        /// In the strip the back swipe goes first: the page's drags (the terminal app's sideways
        /// pan, code and table scrollers, tab cards, the strip, the streamed page) wait for it to
        /// fail. Asked only for a touch the back swipe tracks, so nothing waits away from the edge.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard isPop(recognizer), let touch = stripTouch, touch.phase != .ended, touch.phase != .cancelled else { return false }
            return EdgeBackSwipe.pageGestureWaits(other, page: page, pops: pops)
        }

        /// The back swipe runs alone: a page drag that also allows it (a tab card's swipe) still
        /// waits for it to fail first (above).
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            false
        }

        /// The web page under `point` swipes through its own history from the edge (Safari): it
        /// allows that gesture and has a page to go back to.
        static func webPageWalksHistory(at point: CGPoint, in root: UIView) -> Bool {
            var view = root.hitTest(point, with: nil)
            while let current = view {
                if let web = current as? WKWebView { return web.allowsBackForwardNavigationGestures && web.canGoBack }
                view = current.superview
            }
            return false
        }
    }
}
#endif
