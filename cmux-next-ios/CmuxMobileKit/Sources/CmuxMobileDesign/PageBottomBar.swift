#if os(iOS)
import Observation
import UIKit

/// The bottom bars pages draw themselves in UIKit (a terminal's key row and composer), so the
/// workspace's tabs screen can treat them as every other tab's bottom bar: a sideways swipe on one
/// moves to the tab beside it, and the bar's tab controls sit on its top edge (TabsKit
/// `TabsDataSource.bottomBarFrame`). Pages register their bar's views; the screen asks where the
/// bar on screen is.
@MainActor @Observable
public final class PageBottomBar {
    public static let shared = PageBottomBar()

    @ObservationIgnored private var views: [WeakView] = []
    /// Bumped when a marked view comes or goes, so a screen that asked redraws with the new bar.
    public private(set) var revision = 0

    private struct WeakView { weak var view: UIView? }

    public init() {}

    public func mark(_ view: UIView) {
        views.removeAll { $0.view == nil || $0.view === view }
        views.append(WeakView(view: view))
        revision &+= 1
    }

    /// A marked view moved into or out of a window.
    public func changed() { revision &+= 1 }

    /// The bar on screen in `window`, in its coordinates: the marked, visible views of the page
    /// whose bar is nearest the window's middle (a page beside it, mid-slide, is a screen away),
    /// together. Nil: no marked bar on screen.
    public func frame(in window: UIWindow?) -> CGRect? {
        _ = revision
        guard let window else { return nil }
        views.removeAll { $0.view == nil }
        let shown = views.compactMap { entry -> CGRect? in
            guard let view = entry.view, view.window === window, Self.isVisible(view), view.bounds.height > 1 else { return nil }
            return view.convert(view.bounds, to: window)
        }
        let middle = window.bounds.midX
        guard let nearest = shown.min(by: { abs($0.midX - middle) < abs($1.midX - middle) }),
              window.bounds.intersects(nearest) else { return nil }
        // The views of that one page: the ones over the same stretch of the window.
        return shown.filter { abs($0.midX - nearest.midX) < 1 }.reduce(nearest) { $0.union($1) }
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha < 0.01 { return false }
            current = candidate.superview
        }
        return true
    }
}
#endif
