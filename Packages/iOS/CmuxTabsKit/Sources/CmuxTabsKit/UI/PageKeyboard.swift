#if os(iOS)
import UIKit

/// The keyboard a page holds, taken as the page zooms into its card.
///
/// A page can lose its keyboard for a moment and get it back on its own. When a page stops taking
/// touches (the zoom turns its hit testing off; a terminal page sets `isUserInteractionEnabled`
/// to false as its card is prepared), UIKit resigns the field inside it. The next time SwiftUI
/// moves that page's view to another container, UIKit makes the field first responder again
/// (`-[UIView _postMovedFromSuperview:]`, `_promoteSelfOrDescendantToFirstResponderIfNecessary`).
/// In a probe on 2026-12-05, a terminal composer resigned as a pinch started was first responder
/// again 70 ms later. Its keyboard, queued behind the hide, rose over the grid.
@MainActor
enum PageKeyboard {
    /// Takes the keyboard from a view of the tab screen itself: a page's field, or the toolbar's
    /// address field. A field in an alert or sheet presented over the screen keeps it (Rename
    /// Tab… from a grid card's menu).
    static func end() {
        guard let view = screenResponder() else { return }
        view.resignFirstResponder()
    }

    /// The first responder when it is a view under the window's root view, not one in a
    /// presented alert or sheet (which UIKit puts beside the root view, not inside it).
    private static func screenResponder() -> UIView? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.cmuxTabsKitReportFirstResponder(_:)), to: nil, from: nil, for: nil)
        defer { found = nil }
        guard let view = found as? UIView, let root = view.window?.rootViewController?.view, view.isDescendant(of: root) else {
            return nil
        }
        return view
    }

    fileprivate static weak var found: UIResponder?
}

extension UIResponder {
    /// Sent to the first responder (a nil-target action) so it can name itself.
    @objc fileprivate func cmuxTabsKitReportFirstResponder(_ sender: Any?) {
        PageKeyboard.found = self
    }
}
#endif
