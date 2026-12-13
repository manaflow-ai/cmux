#if os(iOS)
import CmuxMobileDesign
import UIKit

/// The scroll view the proxy indicator belongs to: empty, and it takes a finger only on the strip
/// around its indicator while that shows (`WorkspacesIndicatorProxy`).
final class WorkspacesIndicatorProxyView: UIScrollView {
    /// The strip that takes a finger, in this view's bounds; nil: none.
    var strip: (() -> CGRect?)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, let strip = strip?(), strip.contains(point) else { return nil }
        return self
    }
}

/// The Workspaces list's scroll indicator, `devswitch.workspaces.knob` = `proxy`: the system's
/// own indicator, of an empty scroll view that lies over the list and is as long as all the
/// list's rows.
///
/// The list keeps its pages and its length. The empty scroll view is kept at the list's place in
/// the whole list (`sync`), so its indicator, which the system draws and the system drags, is
/// where the screen is among all the rows. A finger on that indicator scrolls the empty view (the
/// system's own gesture), and the list goes to the place it reached (`seek`: the pages there are
/// asked for, and the rows on screen stay until they are in).
///
/// The system shows an indicator while a finger scrolls its own scroll view. The list is
/// scrolled, not this view, so the indicator is flashed while the list moves.
@MainActor
final class WorkspacesIndicatorProxy: NSObject, UIScrollViewDelegate {
    private weak var list: UICollectionView?
    let view = WorkspacesIndicatorProxyView()
    /// The list's place among all its rows (`WorkspacesListPlace.geometry`).
    var geometry: (() -> WorkspacesListGeometry?)?
    /// Sends the list to a place of the whole list (0 its top, 1 its end).
    var seek: ((CGFloat) -> Void)?
    /// A finger took the indicator.
    var grabbed: (() -> Void)?

    private(set) var isOn = false
    /// The offset being set is the list's place, not a finger's.
    private var syncing = false
    /// The offset being set is the stress bench's: the list follows it as it follows a finger,
    /// and the next pass still brings this view to the list (a finger's hold would not).
    private var benchMoves = false
    /// When a finger last moved the indicator, and when it was last flashed.
    private var fingerAt: CFTimeInterval = 0
    private var flashedAt: CFTimeInterval = 0
    /// Places a finger on the indicator sent the list to (tests, the bench).
    private(set) var fingerMoveCount = 0

    /// How often the indicator is flashed under a moving list, how long it then counts as on
    /// screen (it takes a finger while it is), and how long after a finger's last move the
    /// indicator is still the finger's.
    static let flashEvery: CFTimeInterval = 0.2
    static let shownFor: CFTimeInterval = 1.2
    static let fingerFor: CFTimeInterval = 0.2
    /// The strip of the list around the indicator that takes the finger.
    static let reach = CGSize(width: 28, height: 10)

    func attach(to list: UICollectionView) {
        self.list = list
        view.isHidden = true
        view.backgroundColor = .clear
        view.isOpaque = false
        view.delegate = self
        view.showsVerticalScrollIndicator = true
        view.showsHorizontalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        // The indicator's track is the list's, set in `sync`: this view's own safe area is not
        // the list's (its indicator started 59 pt above the list's on the first build).
        view.automaticallyAdjustsScrollIndicatorInsets = false
        // The list answers a tap on the status bar; this view is no list.
        view.scrollsToTop = false
        // It bounces, as the list does: a finger that holds the indicator past an end of its track
        // has the view pulled past that end, and the list stays at its end (`seek` takes no place
        // outside the list). With no bounce the view sat exactly at its end there, and a finger's
        // least move back took the list with it: 260 rows up as the finger let go (2026-12-06).
        view.bounces = true
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        // Over the cells, whatever order the list adds them in.
        view.layer.zPosition = 1000
        view.strip = { [weak self] in self?.strip() }
        list.addSubview(view)
    }

    /// Whether this indicator is the list's (the switch, and no VoiceOver).
    func refreshMode(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        view.isHidden = !on
        if on { sync() }
    }

    /// A finger moves the indicator now (or did a moment ago).
    var isFingers: Bool { CACurrentMediaTime() - fingerAt < Self.fingerFor || view.isTracking || view.isDragging || view.isDecelerating }

    /// After each layout pass of the list: this view over the list's visible bounds, as long as
    /// all the list's rows, at the list's place. A finger on the indicator keeps the length and
    /// the place it has (the list follows it then).
    func sync() {
        guard isOn, let list, let geometry = geometry?() else { return }
        syncing = true
        defer { syncing = false }
        let bounds = list.bounds
        if view.frame != bounds { view.frame = bounds }
        guard geometry.scrolls else {
            if view.contentSize.height != 0 { view.contentSize = .zero }
            return
        }
        guard !isFingers else { return }
        let insets = list.adjustedContentInset
        let wanted = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if view.contentInset != wanted { view.contentInset = wanted }
        // The list's own track: between the bars, less the list's indicator insets.
        let safe = list.safeAreaInsets, own = list.verticalScrollIndicatorInsets
        let track = UIEdgeInsets(top: safe.top + own.top, left: 0, bottom: safe.bottom + own.bottom, right: safe.right)
        if view.verticalScrollIndicatorInsets != track { view.verticalScrollIndicatorInsets = track }
        let size = CGSize(width: bounds.width, height: geometry.all)
        if abs(view.contentSize.height - size.height) > 0.5 || view.contentSize.width != size.width { view.contentSize = size }
        let y = geometry.place * geometry.range - insets.top
        if abs(view.contentOffset.y - y) > 0.25 { view.contentOffset.y = y }
    }

    /// The list moved: the indicator shows while a finger moves it (or its coast).
    func listScrolled(byFinger: Bool) {
        guard isOn, byFinger else { return }
        show()
    }

    /// Shown for a moment (`flashScrollIndicators`). False: another indicator is in use.
    func flash() -> Bool {
        guard isOn else { return false }
        flashedAt = 0
        show()
        return true
    }

    private func show() {
        let now = CACurrentMediaTime()
        guard now - flashedAt >= Self.flashEvery else { return }
        flashedAt = now
        view.flashScrollIndicators()
    }

    /// The strip around the indicator that takes a finger, while the indicator shows.
    private func strip() -> CGRect? {
        guard isOn, let list, let geometry = geometry?(), geometry.scrolls else { return nil }
        guard isFingers || CACurrentMediaTime() - flashedAt < Self.shownFor else { return nil }
        let reach = Self.reach
        let safe = list.safeAreaInsets, bounds = view.bounds
        let bar = geometry.bar
        let leftToRight = list.effectiveUserInterfaceLayoutDirection == .leftToRight
        let x = leftToRight ? bounds.maxX - safe.right - reach.width : bounds.minX + safe.left
        let top = bounds.minY + safe.top + list.verticalScrollIndicatorInsets.top + bar.top
        return CGRect(x: x, y: top - reach.height, width: reach.width, height: bar.length + reach.height * 2)
    }

    /// The system's indicator as drawn (the stress bench): its top from the top of this view's
    /// bounds, its length and how opaque. A private view, found by its class's name: read only,
    /// in DEBUG builds, and nothing relies on it.
    var drawn: (y: CGFloat, length: CGFloat, alpha: CGFloat, width: CGFloat)? {
        guard isOn else { return nil }
        for sub in view.subviews where sub.bounds.height > sub.bounds.width && String(describing: type(of: sub)).contains("ScrollIndicator") {
            return (sub.frame.minY - view.bounds.minY, sub.frame.height, sub.alpha, sub.frame.width)
        }
        return nil
    }

    /// The stress bench moves the indicator as a finger does: to `place` of the whole list.
    func moveForBench(_ place: CGFloat) {
        guard isOn, let geometry = geometry?(), geometry.scrolls else { return }
        let y = min(max(place, 0), 1) * max(0, view.contentSize.height - view.bounds.height + view.contentInset.top + view.contentInset.bottom)
            - view.contentInset.top
        benchMoves = true
        defer { benchMoves = false }
        if abs(view.contentOffset.y - y) > 0.25 { view.contentOffset.y = y }
    }

    // MARK: A finger on it

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Its own moves follow the list; any other is a finger's (the system's drag of the indicator).
        guard isOn, !syncing else { return }
        let range = scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.top + scrollView.contentInset.bottom
        guard range > 0.5 else { return }
        if !benchMoves {
            let now = CACurrentMediaTime()
            if now - fingerAt >= Self.fingerFor { grabbed?() }
            fingerAt = now
        }
        fingerMoveCount += 1
        seek?(min(max((scrollView.contentOffset.y + scrollView.contentInset.top) / range, 0), 1))
    }
}
#endif
