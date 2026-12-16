#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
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

/// The workspace pages kept built over the list, the newest last, and the `workspacePage` (the
/// shell's count of pages shown by code) each was built for: a page kept off screen keeps the
/// identity it was built with, so a link that shows another workspace never rebuilds it; the
/// page up takes the new count, as a pushed page is built again when code shows it.
public struct KeptPages: Equatable {
    /// The page up and the one left before it: each holds its tabs, transcripts and web views.
    public static let limit = 2

    public private(set) var pages: [Workspace] = []
    private var builtAt: [String: Int] = [:]

    public init() {}

    /// `workspace` came up (shown by `page`): it is the newest, and the oldest past the limit is let go.
    public mutating func show(_ workspace: Workspace, page: Int) {
        builtAt[workspace.id] = page
        pages.removeAll { $0.id == workspace.id }
        pages.append(workspace)
        if pages.count > Self.limit { pages.removeFirst(pages.count - Self.limit) }
        builtAt = builtAt.filter { id, _ in pages.contains { $0.id == id } }
    }

    /// Only `id`'s page stays (another team's workspaces left the list).
    public mutating func keepOnly(_ id: String?) {
        pages.removeAll { $0.id != id }
        builtAt = builtAt.filter { $0.key == id }
    }

    public func contains(_ id: String) -> Bool { pages.contains { $0.id == id } }

    /// The view identity of `id`'s page: the current count for the page up, else the one it was built with.
    public func identity(of id: String, up: Bool, page: Int) -> String {
        "\(id)#\(up ? page : builtAt[id] ?? page)"
    }

    /// What the layer draws: the kept pages still open, the one `top` names last (above the rest) even
    /// before it is kept, and which of them is up. A page not kept yet is built off screen on this pass
    /// and slides in on the next, as a push lays its page out before moving it: built in place under
    /// the slide, a loading transcript's rows moved 36 to 45 pt after they first stood (the chat bench's
    /// cold opens).
    public func layer(top: Workspace?, isOpen: (String) -> Bool) -> (pages: [Workspace], up: String?) {
        var drawn = pages.filter { $0.id != top?.id && isOpen($0.id) }
        if let top { drawn.append(top) }
        return (drawn, top.flatMap { contains($0.id) ? $0.id : nil })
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

    /// Let go `across` points toward the trailing edge at `velocity` (points a second, toward it
    /// positive): past half the page, or flicked after a start, the swipe goes back to the list; else
    /// the page springs back. UIKit's interactive pop decides the same way.
    static func commits(across: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        across > width / 2 || (velocity > 500 && across > 20)
    }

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
                finish(KeptBackSwipe.commits(across: across, velocity: velocity, width: width), control: control)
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

/// Hides a navigation stack's whole UIKit tree from accessibility (VoiceOver, and XCUITest's hit
/// points) while `hidden`: placed in the stack's root page, it marks the stack's navigation
/// controller's view. SwiftUI's `accessibilityHidden` on a `NavigationStack` does not reach the
/// UIKit views the stack hosts: the list under a kept page and a kept page off screen stayed in
/// the tree, and the list's bar, under the page's strip, took the strip's chips' hit points
/// (ChatOpenStillUITests: "no tab chip t-claude").
public struct StackAccessibilityHidden: UIViewControllerRepresentable {
    let hidden: Bool

    public init(_ hidden: Bool) { self.hidden = hidden }

    public func makeUIViewController(context: Context) -> Controller { Controller() }

    public func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hidden = hidden
        controller.apply()
    }

    public final class Controller: UIViewController {
        var hidden = false

        override public func loadView() {
            let view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            self.view = view
        }

        override public func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override public func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        override public func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            apply()
        }

        func apply() {
            // The probe lives in the stack's root page: the stack goes with it, so nothing is unmarked.
            guard let stack = navigationController?.view else { return }
            if stack.accessibilityElementsHidden != hidden { stack.accessibilityElementsHidden = hidden }
        }
    }
}
#endif
