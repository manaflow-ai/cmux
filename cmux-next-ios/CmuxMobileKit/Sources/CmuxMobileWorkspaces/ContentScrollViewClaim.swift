#if os(iOS)
import SwiftUI
import UIKit

/// Names a list its screen's content scroll view for the top and bottom edges
/// (`UIViewController.setContentScrollView(_:for:)`), so the navigation bar's
/// scroll edge, a pull-down search drawer and the tab bar's minimize on scroll
/// follow that list. Put it in the list's background; it finds the list by its
/// accessibility identifier (a ``PagedList``'s `pagedIdentifier`) and claims it
/// for the first view controller above the list, as the Workspaces list's own
/// collection view did before it moved onto PagedList. Claims again when the
/// list it found is replaced or leaves its window.
struct ContentScrollViewClaim: UIViewRepresentable {
    let identifier: String

    func makeUIView(context: Context) -> ClaimView {
        let view = ClaimView()
        view.identifier = identifier
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: ClaimView, context: Context) {
        view.identifier = identifier
        view.claim()
    }

    final class ClaimView: UIView {
        var identifier = ""
        private weak var claimed: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            claim()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            claim()
        }

        func claim() {
            guard let window else { return }
            if let claimed, claimed.window === window { return }
            let root = Self.controller(of: self)?.view ?? window
            guard let list = Self.find(identifier, in: root) ?? Self.find(identifier, in: window),
                  let controller = Self.controller(of: list) else { return }
            controller.setContentScrollView(list, for: .top)
            controller.setContentScrollView(list, for: .bottom)
            claimed = list
        }

        static func controller(of view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UIViewController { return controller }
                responder = next
            }
            return nil
        }

        static func find(_ identifier: String, in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.accessibilityIdentifier == identifier { return scroll }
            for sub in view.subviews {
                if let hit = find(identifier, in: sub) { return hit }
            }
            return nil
        }
    }
}
#endif
