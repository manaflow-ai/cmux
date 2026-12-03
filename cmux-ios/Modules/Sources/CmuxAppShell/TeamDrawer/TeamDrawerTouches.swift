import UIKit
import UIKit.UIGestureRecognizerSubclass

// The team drawer's small touch helpers: the recognizers that only watch, the scrim over the
// pushed card, and the check for a list row slid open on its swipe actions.

/// Gives a pushed screen's back swipe priority over horizontal scrollers at the leading edge
/// (markdown tables, code cards, chip rows). When a touch lands near the edge, each horizontally
/// scrollable view under it waits for the navigation controller's edge pop to fail; the pop fails
/// at once for a touch that is not an edge swipe, so the scroller still scrolls. It never
/// recognizes or delays touches itself.
final class EdgeSwipePriority: UIGestureRecognizer {
    private static let edgeWidth: CGFloat = 28
    private var linked = NSHashTable<UIGestureRecognizer>.weakObjects()

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        defer { state = .failed }
        guard let view, let touch = touches.first else { return }
        let point = touch.location(in: view)
        let leading = view.effectiveUserInterfaceLayoutDirection == .leftToRight ? point.x : view.bounds.width - point.x
        guard leading <= Self.edgeWidth, let hit = view.hitTest(point, with: event) else { return }
        var scrollers: [UIScrollView] = []
        var responder: UIResponder? = hit
        while let current = responder {
            if let scroll = current as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1 {
                scrollers.append(scroll)
            }
            if let navigation = current as? UINavigationController, navigation.viewControllers.count > 1 {
                guard let pop = navigation.interactivePopGestureRecognizer else { return }
                for scroll in scrollers where !linked.contains(scroll.panGestureRecognizer) {
                    scroll.panGestureRecognizer.require(toFail: pop)
                    linked.add(scroll.panGestureRecognizer)
                }
                // Waiting is not always enough: over a page that scrolls both ways the pop still
                // yielded and the page bounced. A scroller at its leading edge has nothing to
                // scroll back to, so it sits this edge touch out.
                for scroll in scrollers where scroll.contentOffset.x <= -scroll.adjustedContentInset.left + 0.5 {
                    scroll.panGestureRecognizer.isEnabled = false
                    scroll.panGestureRecognizer.isEnabled = true
                }
                return
            }
            responder = current.next
        }
    }
}

/// Reports each touch-down and fails at once: it never recognizes, delays or cancels touches.
final class TouchDownProbe: UIGestureRecognizer {
    private let began: () -> Void

    init(began: @escaping () -> Void) {
        self.began = began
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        began()
        state = .failed
    }
}

/// The scrim over the pushed card. VoiceOver reads it as "Close teams".
final class TeamDrawerScrim: UIView {
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

/// Whether a list on screen has a row slid open on its swipe actions, so the drawer can follow
/// Mail and Messages: while a row's actions are open, a rightward swipe closes them and never
/// opens the drawer. The app's lists are UIKit list layouts (`PagedList`) and system lists; an
/// open row is a cell away from its laid-out place.
@MainActor
enum OpenListRows {
    /// Whether a visible list (collection or table view) under `root` has a row slid open. A
    /// vertical list's cells are not walked (no list of rows lives inside a row): the walk runs on
    /// every touch-down that could open the drawer, and a list's cells hold most of the screen's
    /// views.
    static func hasOpenRow(in root: UIView) -> Bool {
        guard !root.isHidden, root.alpha > 0.01, root.window != nil else { return false }
        if let collection = root as? UICollectionView {
            if hasOpenRow(collection) { return true }
            if isVerticalList(collection) { return false }
        }
        if let table = root as? UITableView { return hasOpenRow(table) }
        return root.subviews.contains { hasOpenRow(in: $0) }
    }

    /// No sideways scrolling: a list, not a grid row, pager or carousel.
    private static func isVerticalList(_ collection: UICollectionView) -> Bool {
        collection.bounds.width > 1 && collection.contentSize.width <= collection.bounds.width + 1
    }

    /// A list's cells share one leading edge; the open row's cell is slid off it (its layout
    /// attributes slide with it, so they cannot tell). Only a vertical list counts: no sideways
    /// scrolling, and rows (cells nearly as wide as the list). A grid, a pager or a carousel has
    /// cells at different edges by design.
    private static func hasOpenRow(_ collection: UICollectionView) -> Bool {
        let width = collection.bounds.width
        guard width > 1, collection.contentSize.width <= width + 1 else { return false }
        let cells = collection.visibleCells.filter { !$0.isHidden && $0.bounds.width > 1 }
        guard !cells.isEmpty, cells.allSatisfy({ $0.bounds.width >= width * 0.8 }) else { return false }
        return hasSlidCell(cells.map(\.frame.minX))
    }

    /// Whether any of these leading edges is off the one most cells share, or left of the list's
    /// content (a lone open row).
    nonisolated static func hasSlidCell(_ edges: [CGFloat]) -> Bool {
        guard let first = edges.first else { return false }
        if edges.contains(where: { $0 < -0.5 }) { return true }
        var counts: [CGFloat: Int] = [:]
        for edge in edges { counts[(edge * 2).rounded() / 2, default: 0] += 1 }
        let shared = counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? first
        return edges.contains { abs($0 - shared) > 0.5 }
    }

    private static func hasOpenRow(_ table: UITableView) -> Bool {
        for path in table.indexPathsForVisibleRows ?? [] {
            guard let cell = table.cellForRow(at: path) else { continue }
            if isSlid(cell, from: table.rectForRow(at: path)) { return true }
        }
        return false
    }

    /// UIKit slides an open row's cell off its laid-out place, over the actions. The actions' own
    /// view stays in the hierarchy at full width after the row closes, so it says nothing about
    /// open rows.
    private static func isSlid(_ cell: UIView, from laidOut: CGRect) -> Bool {
        if cell.frame.minX < laidOut.minX - 0.5 { return true }
        // Only leftward: editing mode moves a table cell's content to the right.
        guard let content = (cell as? UITableViewCell)?.contentView else { return false }
        return content.frame.minX < -0.5 || content.transform.tx < -0.5
    }
}
