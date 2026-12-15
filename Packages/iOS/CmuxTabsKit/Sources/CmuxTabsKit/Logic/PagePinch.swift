import Foundation

/// Who a pinch on a tab's page belongs to: the page's own zoom, or the zoom out to the tab grid.
///
/// Safari's rule (Aziz, 2026-12-14, checked against Safari on the simulator): it is decided when
/// the fingers come down. A page that can still zoom out keeps the whole pinch, even once it
/// reaches its smallest zoom halfway through; only a new pinch on a page already at its smallest
/// zoom (or one that cannot zoom) can open the grid, and only by closing (a spread zooms the page).
enum PagePinch {
    /// Closing past this (relative finger distance) drives the tab zoom.
    static let engageIn: CGFloat = 0.96
    /// Spreading past this gives the pinch to the page.
    static let rejectOut: CGFloat = 1.005

    enum Decision: Equatable, Sendable { case pending, engaged, rejected }

    /// The decision for one sample of a pinch on the page. `couldZoomOut` is the page's state when
    /// the pinch began, never re-read while it runs.
    static func decide(couldZoomOut: Bool, scale: CGFloat) -> Decision {
        if couldZoomOut { return .rejected }
        if scale <= engageIn { return .engaged }
        if scale > rejectOut { return .rejected }
        return .pending
    }
}

/// A page's zoom as the tab grid's pinch reads it (`TabsDataSource.contentCanZoomOut`).
public struct TabsKitPageZoom {
    public init() {}
    /// Relative slack over the smallest zoom: a page a hair above it (a rounding, the end of a
    /// bounce) counts as at its smallest.
    public static let epsilon: CGFloat = 0.01

    /// The page can still zoom out: `zoomScale` (a scroll view's) is above `minimumZoomScale`.
    public static func canZoomOut(zoomScale: CGFloat, minimumZoomScale: CGFloat) -> Bool {
        zoomScale > minimumZoomScale * (1 + epsilon)
    }
}
