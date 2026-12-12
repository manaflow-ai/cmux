/// A pane that shows cached content: the owner side of ``SurfaceLedger``, which names its owners by identifier
/// and its surfaces by tab key. The view cache tells the presenter when the ledger took a surface from it.
@MainActor
public protocol SurfacePresenter: AnyObject {
    /// `key`'s view now belongs to another presenter, or its surface was
    /// destroyed. Drop the view if it is still installed here; do not
    /// withdraw or pause it.
    func surfaceWasDisplaced(_ key: String)
    /// `key`, which another presenter took from this one, has no presenter now (it went, or showed another tab):
    /// show it again if it is still the selected tab and nothing shows here.
    func surfaceIsFree(_ key: String)
}

/// A presenter the cache holds without keeping it alive (a closed pane goes).
public struct WeakPresenter {
    public weak var value: (any SurfacePresenter)?

    public init(value: (any SurfacePresenter)?) { self.value = value }
}
