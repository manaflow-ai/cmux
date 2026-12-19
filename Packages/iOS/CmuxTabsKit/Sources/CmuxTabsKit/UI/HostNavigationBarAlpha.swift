#if os(iOS)
import SwiftUI
import UIKit

/// The host bar's alpha as the page holds it, and how many of UIKit's writes were put back: UI tests
/// read it from the workspace's pass-through marker (`workspace.navPassThrough`).
@MainActor
public struct HostBarAlphaReading {
    public init() {}
    static var putBack = 0
    static weak var probe: HostNavigationBarAlpha.Probe?
    public static var line: String {
        let now = probe.map { "target=\($0.target) alpha=\($0.navigationBar.map { "\($0.alpha)" } ?? "none")" } ?? "no-probe"
        return "barAlpha \(now) putBack=\(putBack)"
    }
}

/// With a host bar (`TabsKitTheme.Metrics.hostBar`) Back and Tabs are the host navigation bar's items,
/// standing in for the kit's own side circles. Those faded with the kit's top row: out as the tab
/// drawer opens over it, back as it closes, and away while the address field is up. The host's bar
/// does the same on the very animation that moves the row: `context.animate` runs the alpha change
/// on the SwiftUI transaction that set the value, so it matches the row frame for frame. A bar at 0
/// takes no touch, so the drawer and the field under it get them.
///
/// The bar is the navigation controller's, and UIKit writes its alpha too: when the app comes back to
/// the foreground (after a screenshot's editor, the app switcher) the controller lays its bars out
/// again (`_updateBarsForCurrentInterfaceOrientationAndForceBarLayout:`, `_positionNavigationBarHidden:edge:`)
/// and sets the shown bar's alpha to 1, so Back and Tabs sat over the open drawer, on its close
/// button (Aziz, 2026-12-15). While this page is in a window and no push or pop runs, the probe
/// watches the bar's alpha and puts any other write back to its own value.
///
/// The bar also takes the page's light or dark (`scheme`, the strip's): the strip between Back and
/// Tabs reads it from the page's top color, so a dark terminal theme in light mode drew a dark
/// capsule between pale Back and Tabs. The page gives the bar back as its pop or push starts, so
/// the next page's items morph in their own appearance.
struct HostNavigationBarAlpha: UIViewControllerRepresentable {
    var alpha: CGFloat
    /// The system buttons flank the strip. Give their glass the same page appearance.
    var scheme: ColorScheme?

    func makeUIViewController(context: Context) -> Holder { Holder() }

    func updateUIViewController(_ holder: Holder, context: Context) {
        let probe = holder.probe
        probe.target = alpha
        probe.scheme = scheme
        probe.updateAppearance()
        guard let bar = probe.navigationBar else { return }
        // The bar may be found only now (the page was not in its navigation controller yet when it
        // joined the window): hold it from here on.
        if probe.window != nil { probe.hold(bar) }
        guard bar.alpha != alpha else { return }
        context.animate { bar.alpha = alpha }
    }

    static func dismantleUIViewController(_ holder: Holder, coordinator: ()) {
        holder.probe.restore()
    }

    /// The probe's controller: a child of the page's, so it hears the page leave as a pop or a push
    /// over it starts, not when the page's view leaves the window once it has ended.
    final class Holder: UIViewController {
        let probe = Probe()

        override func loadView() { view = probe }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            probe.leaving = false
            probe.updateAppearance()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            probe.leave(transitionCoordinator)
        }
    }

    final class Probe: UIView {
        var target: CGFloat = 1
        var scheme: ColorScheme?
        /// A pop or a push over the page runs: the bar is the next page's.
        var leaving = false
        private weak var bar: UINavigationBar?
        /// The probe whose page's appearance the bar has now (a page that replaces another in place
        /// joins the window before the old one leaves it).
        private static weak var styleOwner: Probe?
        /// The bar's alpha, watched while this page is in a window.
        private var watch: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        /// The push or pop running in this page's navigation controller, if one runs.
        private var transition: UIViewControllerTransitionCoordinator? {
            var responder: UIResponder? = self
            while let current = responder, !(current is UINavigationController) { responder = current.next }
            return (responder as? UINavigationController)?.transitionCoordinator
        }

        /// Waits on a transition to settle before putting the bar back: once it ends.
        private var settlesAfterTransition = false

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        /// The navigation bar of the page this view is in.
        var navigationBar: UINavigationBar? {
            if let bar { return bar }
            bar = enclosingNavigationBar
            return bar
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            updateAppearance()
            guard let bar = navigationBar else { return }
            if bar.alpha != target { bar.alpha = target }
            hold(bar)
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil { restore() }
        }

        /// Another write to the bar's alpha is put back to this page's value. While a push or pop
        /// runs the bar belongs to the transition (a page leaving gives its bar back whole); once it
        /// ends with this page still in its window (a cancelled back swipe, a page popped off it),
        /// the bar takes this page's value again.
        func hold(_ bar: UINavigationBar) {
            guard watch == nil else { return }
            HostBarAlphaReading.probe = self
            watch = bar.observe(\.alpha, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.putBack() }
            }
        }

        private func putBack() {
            guard window != nil, let bar, bar.alpha != target else { return }
            if let transition {
                guard !settlesAfterTransition else { return }
                settlesAfterTransition = true
                // Set here, not through putBack(): the coordinator may still be the controller's
                // while its completions run.
                transition.animate(alongsideTransition: nil) { [weak self] _ in
                    guard let self else { return }
                    self.settlesAfterTransition = false
                    guard self.window != nil, let bar = self.bar, bar.alpha != self.target else { return }
                    HostBarAlphaReading.putBack += 1
                    bar.alpha = self.target
                }
                return
            }
            HostBarAlphaReading.putBack += 1
            bar.alpha = target
        }

        // Scope the override to this column. The grid and the next page inherit their own appearance.
        func updateAppearance() {
            guard window != nil, !leaving, let bar = navigationBar else { return }
            guard let scheme else {
                restoreAppearance()
                return
            }
            Self.styleOwner = self
            let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
            if bar.overrideUserInterfaceStyle != style { bar.overrideUserInterfaceStyle = style }
        }

        /// The page is leaving: the bar follows the window again as the transition starts; a
        /// cancelled back swipe gives it this page's appearance again.
        func leave(_ transition: UIViewControllerTransitionCoordinator?) {
            leaving = true
            restoreAppearance()
            transition?.animate(alongsideTransition: nil) { [weak self] context in
                guard let self, context.isCancelled else { return }
                self.leaving = false
                self.updateAppearance()
            }
        }

        /// Only the page that set the bar's appearance clears it.
        private func restoreAppearance() {
            guard Self.styleOwner === self else { return }
            Self.styleOwner = nil
            if bar?.overrideUserInterfaceStyle != .unspecified { bar?.overrideUserInterfaceStyle = .unspecified }
        }

        /// The page left: the bar is the next page's (or the list's) again, fully shown.
        func restore() {
            restoreAppearance()
            if HostBarAlphaReading.probe === self { HostBarAlphaReading.probe = nil }
            watch?.invalidate()
            watch = nil
            bar?.alpha = 1
            bar = nil
        }
    }
}

extension UIView {
    /// The navigation bar in this column, even when another stack is visible alongside it.
    var enclosingNavigationBar: UINavigationBar? {
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController, let bar = controller.navigationController?.navigationBar {
                return bar
            }
            responder = current.next
        }
        return nil
    }
}
#endif
