#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

extension View {
    /// The navigation bar is this page's own: shown or hidden by the page itself, every time it
    /// comes on top of its stack, however it got there (a tap, Back, the edge swipe, or a path
    /// that code set: a link, a notification, the launch restore, New Task).
    ///
    /// SwiftUI's `.toolbar(_:for: .navigationBar)` alone left the Workspaces list with no bar at
    /// all after Back from a workspace that code opened (Aziz, 2026-12-04: "when I exited out of
    /// it the top toolbar is nonexistent"): the workspace page hides the bar, and a root that never
    /// showed before the push (its tab selected and the page pushed in one update) never asked for
    /// it back. So the page's navigation controller also takes the value from UIKit, as a UIKit
    /// page does in `viewWillAppear`: when the page appears, after each update, and when a push or
    /// pop that was running as it appeared ends.
    public func navigationBarOwned(_ visibility: Visibility) -> some View {
        modifier(NavigationBarOwner(hidden: visibility == .hidden))
    }
}

struct NavigationBarOwner: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .toolbar(hidden ? .hidden : .visible, for: .navigationBar)
            .background(NavigationBarEnforcer(hidden: hidden))
    }
}

/// Puts the page's bar state on its navigation controller while the page is on top of it.
struct NavigationBarEnforcer: UIViewControllerRepresentable {
    let hidden: Bool

    func makeUIViewController(context: Context) -> Controller { Controller(hidden: hidden) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hidden = hidden
        controller.applyAfterUpdate()
    }

    final class Controller: UIViewController {
        var hidden: Bool
        /// A change from an update waits for the update to end: changing the bar inside SwiftUI's
        /// update changes the safe area the views being computed read (the tab bar's cycle, #74470).
        private var pendingUpdate = false
        /// A push or pop runs: the state goes on again once it ends (an interactive pop that is
        /// cancelled puts the other page back on top).
        private var waitsOnTransition = false

        init(hidden: Bool) {
            self.hidden = hidden
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func loadView() {
            let view = WindowView()
            view.onWindow = { [weak self] in self?.apply(animated: false) }
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            self.view = view
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            NavigationTransitions.shared.track(navigationController)
            apply(animated: animated)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply(animated: false)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            // Never mid-transition from a layout pass: the appear callbacks own those frames.
            if navigationController?.transitionCoordinator == nil { apply(animated: false) }
        }

        func applyAfterUpdate() {
            guard !pendingUpdate else { return }
            pendingUpdate = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingUpdate = false
                self.apply(animated: self.view.window != nil)
            }
        }

        /// The bar takes this page's state when the page is the top of its stack; a page under
        /// another, or a stack of a tab not on screen, says nothing.
        func apply(animated: Bool) {
            guard let navigation = navigationController, let page = page(in: navigation) else { return }
            NavigationTransitions.shared.setBar(hidden: hidden, of: page)
            guard navigation.topViewController === page else { return }
            if let coordinator = navigation.transitionCoordinator, !waitsOnTransition {
                waitsOnTransition = true
                coordinator.animate(alongsideTransition: nil) { [weak self, weak navigation] context in
                    self?.waitsOnTransition = false
                    let cancelled = context.isCancelled
                    // Whichever page is on top once it ends: a cancelled back swipe puts the page that
                    // was leaving back on top, and it may hear of it from no appear callback.
                    DispatchQueue.main.async {
                        guard let navigation else { return }
                        if cancelled { NavigationTransitions.shared.resyncItems(navigation) }
                        NavigationTransitions.shared.settle(navigation)
                    }
                }
            }
            guard navigation.isNavigationBarHidden != hidden else { return }
            // Mid push or pop the bar moves with it (UIKit runs it alongside, the finger's too).
            let alongside = animated || navigation.transitionCoordinator != nil
            navigation.setNavigationBarHidden(hidden, animated: alongside && view.window != nil)
        }

        /// The stack's page that holds this controller: its ancestor whose parent is `navigation`.
        private func page(in navigation: UINavigationController) -> UIViewController? {
            var current: UIViewController? = self
            while let controller = current {
                if controller.parent === navigation { return controller }
                current = controller.parent
            }
            return nil
        }
    }

    /// Says when it joins a window: a page revealed by a pop is put back in the window before its
    /// controllers hear of it.
    final class WindowView: UIView {
        var onWindow: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onWindow?() }
        }
    }
}

/// The shell's navigation stacks that are on screen, so code that moves the app (a link, a
/// notification, the launch restore) waits for what is drawing to settle before its next step:
/// a tab it just selected is drawn, and no push or pop is running. Stacks join on their pages'
/// first appearance (``View/navigationBarOwned(_:)``).
@MainActor
public final class NavigationTransitions {
    public static let shared = NavigationTransitions()

    private let stacks = NSHashTable<UINavigationController>.weakObjects()

    public init() {}

    /// Each page's own bar state, as its owner last said it.
    private let bars = NSMapTable<UIViewController, NSNumber>.weakToStrongObjects()

    func track(_ navigation: UINavigationController?) {
        guard let navigation, !stacks.contains(navigation) else { return }
        stacks.add(navigation)
    }

    func setBar(hidden: Bool, of page: UIViewController) {
        bars.setObject(NSNumber(value: hidden), forKey: page)
    }

    /// Puts the bar of the page on top of `navigation` once no push or pop runs there; a page that
    /// never said is left as it is.
    func settle(_ navigation: UINavigationController) {
        guard navigation.transitionCoordinator == nil, let top = navigation.topViewController,
              let hidden = bars.object(forKey: top)?.boolValue, navigation.isNavigationBarHidden != hidden else { return }
        navigation.setNavigationBarHidden(hidden, animated: false)
    }

    /// After a cancelled back swipe the bar shows the items of the page on top again. SwiftUI may set
    /// the bar items of the page the swipe was revealing while the finger is down (its screen redraws
    /// as it appears), and UIKit then leaves that page's items on the bar over the page that stayed:
    /// the Chief root's Teams and … over Chief's info page (2026-12-10). Setting the stack's own pages
    /// again, unchanged, makes the bar take each page's item anew.
    func resyncItems(_ navigation: UINavigationController) {
        // The bar may name the right item yet still draw the other page's buttons: every cancelled
        // swipe with the bar showing sets the pages again (no appearance callbacks: the top is the same).
        guard navigation.transitionCoordinator == nil, !navigation.isNavigationBarHidden else { return }
        navigation.setViewControllers(navigation.viewControllers, animated: false)
    }

    /// Whether a tracked stack is in a window: with none (no screen, as in a unit test), a move's
    /// steps run at once.
    public var isOnScreen: Bool { stacks.allObjects.contains { $0.viewIfLoaded?.window != nil } }

    /// Whether a tracked stack is mid push or pop now.
    public var isTransitioning: Bool { stacks.allObjects.contains { $0.transitionCoordinator != nil } }

    /// Runs `body` once the change made before this call has been drawn (the next frame) and no
    /// tracked stack is mid push or pop; at once with no stack on screen.
    public func afterTransitions(_ body: @escaping @MainActor () -> Void) {
        guard isOnScreen else {
            body()
            return
        }
        NextFrame.run { [weak self] in
            guard let self else { return }
            if let coordinator = self.stacks.allObjects.lazy.compactMap({ $0.transitionCoordinator }).first {
                coordinator.animate(alongsideTransition: nil) { _ in
                    // Out of UIKit's transition end, then look again (another may have started).
                    DispatchQueue.main.async { self.afterTransitions(body) }
                }
            } else {
                body()
            }
        }
    }
}

/// One callback on the next display frame: SwiftUI has applied the updates made before it.
@MainActor
private final class NextFrame: NSObject {
    private var link: CADisplayLink?
    private var body: (@MainActor () -> Void)?
    /// Each waiting frame keeps itself until it fires.
    private static var waiting: Set<NextFrame> = []

    static func run(_ body: @escaping @MainActor () -> Void) {
        let frame = NextFrame()
        frame.body = body
        let link = CADisplayLink(target: frame, selector: #selector(fire))
        frame.link = link
        waiting.insert(frame)
        link.add(to: .main, forMode: .common)
    }

    @objc private func fire() {
        link?.invalidate()
        link = nil
        Self.waiting.remove(self)
        let body = self.body
        self.body = nil
        body?()
    }
}
#endif
