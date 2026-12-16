#if os(iOS)
import CmuxMobileDesign
import Observation
import SwiftUI
import UIKit
import WebKit

/// A workspace page kept built over the Workspaces list instead of pushed (the shell's
/// `WorkspacesScreen.keptLayer`): a push builds the page inside the push's first frame (100 to
/// 180 ms on an iPhone 17 Pro simulator, the chat bench's `open` pass), a kept page shown again
/// only slides in. The page is its own navigation stack's root, so what a push gives it for free
/// comes from here: its Back, its back swipe, and being told when it shows and hides.
public struct KeptPageControl {
    /// On screen (it slid in), or kept off screen beside it.
    public var shown: Bool
    /// The page asked to go back to the list (Back, its workspace closed).
    public var close: @MainActor () -> Void
    /// The back swipe's place, shared with the page's slide and the list's parallax.
    public var drag: KeptPageDrag

    public init(shown: Bool, close: @escaping @MainActor () -> Void, drag: KeptPageDrag) {
        self.shown = shown
        self.close = close
        self.drag = drag
    }
}

/// How far the back swipe has moved the page on screen toward the trailing edge, in points (0 at
/// rest). Read only by the slide's modifiers, so a swipe's frames redraw nothing else.
@MainActor @Observable public final class KeptPageDrag {
    public var x: CGFloat = 0
    public init() {}
}

/// A kept page's back swipe: from the leading edge strip only, by `EdgeBackSwipe`'s rule, as
/// `WorkspaceBackSwipe` makes a pushed page's. Its own pan (the page is its stack's root, so the
/// navigation's pops never begin): it drags the page and, let go past half way or flicked, takes it
/// back to the list; else the page springs back with nothing about it changed (keyboard, first
/// responder, scroll place). While the page's own stack has a page pushed over it, that page's
/// pops are the swipe (`WorkspaceBackSwipe`) and this one stays out.
struct KeptBackSwipe: UIViewControllerRepresentable {
    let control: KeptPageControl

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.control = control
        controller.take()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var control: KeptPageControl?
        private var pan: UIPanGestureRecognizer?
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

        /// The page: its stack's view.
        private var page: UIView? { navigationController?.view }

        private var rightToLeft: Bool { view.effectiveUserInterfaceLayoutDirection == .rightToLeft }

        /// On screen, at its stack's root, with no push or pop of its own running.
        private var canPop: Bool {
            guard control?.shown == true, let navigation = navigationController else { return false }
            return navigation.viewControllers.count == 1 && navigation.transitionCoordinator == nil
        }

        func take() {
            guard pan == nil, let navigation = navigationController else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            navigation.view.addGestureRecognizer(pan)
            self.pan = pan
            EdgeBackSwipe.registerRootPop(pan, for: navigation)
            #if DEBUG
            EdgeSwipeProbe.watch(pan)
            EdgeSwipeProbe.install(in: view.window)
            #endif
        }

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            guard let control, let page else { return }
            let width = max(page.bounds.width, 1)
            let sign: CGFloat = rightToLeft ? -1 : 1
            let across = max(0, pan.translation(in: page).x * sign)
            switch pan.state {
            case .began, .changed:
                control.drag.x = min(across, width)
            case .ended:
                let velocity = pan.velocity(in: page).x * sign
                let commit = across > width / 2 || (velocity > 500 && across > 20)
                finish(commit, control: control)
            default:
                finish(false, control: control)
            }
        }

        private func finish(_ commit: Bool, control: KeptPageControl) {
            stripTouch = nil
            touchDown = nil
            withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) {
                control.drag.x = 0
                if commit { control.close() }
            }
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard recognizer === pan, let window = view.window else { return false }
            let point = touch.location(in: window)
            let owner = EdgeBackSwipe.owner(
                touchDownX: point.x, width: window.bounds.width, rightToLeft: rightToLeft, canPop: canPop,
                excluded: NavigationPopExclusion.shared.excludes(point, in: window),
                webPageHasHistory: { WorkspaceBackSwipe.Controller.webPageWalksHistory(at: point, in: window) }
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
            guard recognizer === pan, canPop, let window = view.window, let start = touchDown else { return false }
            return EdgeBackSwipe.shouldBegin(touchDown: start, location: recognizer.location(in: window),
                                             width: window.bounds.width, rightToLeft: rightToLeft)
        }

        /// In the strip the back swipe goes first: the page's drags wait for it to fail.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard recognizer === pan, let pan, let touch = stripTouch, touch.phase != .ended, touch.phase != .cancelled else { return false }
            return EdgeBackSwipe.pageGestureWaits(other, page: page, pops: [pan])
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            false
        }
    }
}

/// A kept page's back swipe, and what a push's appear and disappear tell a pushed page when a
/// kept one is shown again or slid away.
struct KeptPageHooks: ViewModifier {
    let kept: KeptPageControl?
    let source: WorkspaceTabsSource

    func body(content: Content) -> some View {
        if let kept {
            content
                .background(KeptBackSwipe(control: kept))
                .onChange(of: kept.shown) { _, shown in
                    if shown {
                        source.shownAgain()
                    } else {
                        // Its field gives the keyboard up, as a popped page's does.
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        source.screenDisappeared()
                    }
                }
        } else {
            content
        }
    }
}

/// The kept page's slide: off screen past the trailing edge when kept, at rest when shown, and
/// where the back swipe holds it.
public struct KeptPageSlide: ViewModifier {
    let shown: Bool
    let width: CGFloat
    let drag: KeptPageDrag
    @Environment(\.layoutDirection) private var direction

    public init(shown: Bool, width: CGFloat, drag: KeptPageDrag) {
        self.shown = shown
        self.width = width
        self.drag = drag
    }

    public func body(content: Content) -> some View {
        let x = shown ? drag.x : width + 24
        content
            // A pushed page's edge shadow over the list under it.
            .shadow(color: .black.opacity(shown ? 0.12 : 0), radius: 10, x: -2)
            .offset(x: direction == .rightToLeft ? -x : x)
    }
}

/// The list under a kept page: as under a push, it sits a third of its width toward the leading
/// edge while the page is up and follows the back swipe back.
public struct KeptPageParallax: ViewModifier {
    let covered: Bool
    let width: CGFloat
    let drag: KeptPageDrag
    @Environment(\.layoutDirection) private var direction

    public init(covered: Bool, width: CGFloat, drag: KeptPageDrag) {
        self.covered = covered
        self.width = width
        self.drag = drag
    }

    public func body(content: Content) -> some View {
        let progress = covered ? 1 - min(drag.x / max(width, 1), 1) : 0
        let x = -width * 0.3 * progress
        content.offset(x: direction == .rightToLeft ? -x : x)
    }
}
#endif
