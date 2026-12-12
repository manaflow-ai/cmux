#if os(iOS)
import SwiftUI
import UIKit

/// With a host bar (`TabsKitTheme.Metrics.hostBar`) Back and Tabs are the host navigation bar's items,
/// standing in for the kit's own side circles. Those faded with the kit's top row: out as the tab
/// drawer opens over it, back as it closes, and away while the address field is up. The host's bar
/// does the same on the very animation that moves the row: `context.animate` runs the alpha change
/// on the SwiftUI transaction that set the value, so it matches the row frame for frame. A bar at 0
/// takes no touch, so the drawer and the field under it get them.
struct HostNavigationBarAlpha: UIViewRepresentable {
    var alpha: CGFloat

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.target = alpha
        guard let bar = probe.navigationBar, bar.alpha != alpha else { return }
        context.animate { bar.alpha = alpha }
    }

    static func dismantleUIView(_ probe: Probe, coordinator: ()) {
        probe.restore()
    }

    final class Probe: UIView {
        var target: CGFloat = 1
        private weak var bar: UINavigationBar?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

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
            if window != nil, let bar = navigationBar, bar.alpha != target { bar.alpha = target }
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil { restore() }
        }

        /// The page left: the bar is the next page's (or the list's) again, fully shown.
        func restore() {
            bar?.alpha = 1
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
