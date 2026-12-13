#if os(iOS)
import UIKit

/// One row of a `TGListView`. The list asks for the row's exact height before it places it
/// (never an estimate), and for a content view only while the row is near the viewport.
@MainActor
protocol TGListItem: AnyObject, Sendable {
    var id: String { get }
    /// Changes when what the row draws changes.
    var revision: Int { get }
    /// The row's exact height at `width`.
    func height(width: CGFloat) -> CGFloat
    /// A content view drawing the row at `size`.
    func makeContent(size: CGSize) -> UIView
    /// The row changed (its revision, or the list's width): draw it again at `size`.
    func update(_ content: UIView, size: CGSize)
    /// The row left the viewport's surroundings: its content view can be reused.
    func recycle(_ content: UIView)
}

/// How a `TGListView` change is shown.
enum TGListAnimation {
    /// Inside a UIKit animation that is already running (the keyboard's): moves take its curve.
    case inherited
    case spring(duration: TimeInterval)
    case curve(duration: TimeInterval, UIView.AnimationOptions)
}

/// What stays where it is when the rows change.
enum TGListAnchor {
    /// At the newest row: it stays on the near inset (new rows push older ones away). Elsewhere:
    /// the rows the reader sees keep their places.
    case automatic
    /// The row's far edge (its top on screen) stays where it is: a disclosure opening downward.
    case rowFarEdge(String)
    /// The newest row on the near inset.
    case newest
    /// The row's far edge `fromFar` points under the far inset.
    case row(String, fromFar: CGFloat)
}

/// A chat list built the way Telegram's `ListView` is (Telegram-iOS `Display/ListView.swift`):
///
/// - The list is upside down (a half turn): index 0 is the newest row and sits against the
///   composer; each row's content is turned back upright.
/// - A hidden scroll view supplies only the finger's physics (drag, momentum, rubber band). Its
///   offset's change moves the rows; the list writes the offset back from where the rows are, with a
///   large fixed range while an end of the list is not near.
/// - Only rows near the viewport have views. Every row placed has its exact height: nothing is
///   estimated, so nothing is corrected after it shows.
/// - Every change names what stays still (`TGListAnchor`). Rows are moved to their new places at
///   once and the move is shown by one animation on the container (or per row when rows move by
///   different amounts), never by the scroll offset.
///
/// Coordinates inside are the turned ones: y grows from the composer's side (near) to the oldest
/// row's side (far).
@MainActor
final class TGListView: UIView, UIScrollViewDelegate {
    @MainActor
    private final class Node {
        let view = UIView()
        var content: UIView?
        var item: TGListItem
        var index = 0
        var frame = CGRect.zero
        var appliedRevision = Int.min
        var appliedSize = CGSize.zero
        init(item: TGListItem) {
            self.item = item
            view.clipsToBounds = true
        }
    }

    private static let infinite: CGFloat = 10_000
    private let flip = UIView()
    private let rowsView = UIView()
    let scroller = UIScrollView()
    private(set) var items: [TGListItem] = []
    private var itemsVersion = -1
    private var indexByID: [String: Int] = [:]
    private var nodes: [Node] = []
    private var ghosts: [Node] = []
    private var ignoresScroll = false
    private var lastOffset: CGFloat = 0
    private var laidOutSize = CGSize.zero
    private var positioned = false
    /// Rows this far past the viewport keep their views.
    var preload: CGFloat = 600
    /// Content shorter than the viewport starts at the far inset (the top of the screen).
    var shortContentAtFar = true
    private(set) var nearInset: CGFloat = 0
    private(set) var farInset: CGFloat = 0

    // MARK: Owner hooks

    /// The rows moved under the finger or its momentum; `fingerTravel` is the move while a finger is down.
    var onScroll: ((_ fingerTravel: CGFloat?) -> Void)?
    var onBeginDragging: (() -> Void)?
    var onEndScrolling: (() -> Void)?
    /// The rows with views changed (indices into `items`).
    var onLoadedRange: ((ClosedRange<Int>) -> Void)?
    /// The list has a new width: row heights are asked again.
    var onWidthChange: (() -> Void)?
    /// A change or a scroll step finished.
    var onApplied: (() -> Void)?
    /// The reader counts as on the newest row within this distance of it: new rows and a growing
    /// answer bring the list back onto the near inset.
    var followSlack: CGFloat = 80

    // MARK: Counters (the perf dashboard and the bench)

    private(set) var applies = 0
    private(set) var nodesMade = 0
    private(set) var maxApplySeconds: Double = 0
    var nodeCount: Int { nodes.count }

    override init(frame: CGRect) {
        super.init(frame: frame)
        flip.transform = CGAffineTransform(rotationAngle: .pi)
        addSubview(flip)
        flip.addSubview(rowsView)
        scroller.isHidden = true
        scroller.delegate = self
        scroller.contentInsetAdjustmentBehavior = .never
        scroller.showsVerticalScrollIndicator = false
        scroller.showsHorizontalScrollIndicator = false
        scroller.alwaysBounceVertical = true
        scroller.scrollsToTop = false
        scroller.keyboardDismissMode = .interactive
        flip.addSubview(scroller)
        // The scroll view is never hit (it is hidden): its pan reads the finger on the rows.
        flip.addGestureRecognizer(scroller.panGestureRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isTracking: Bool { scroller.isTracking }
    var isMoving: Bool { scroller.isTracking || scroller.isDragging || scroller.isDecelerating }
    var panGestureRecognizer: UIPanGestureRecognizer { scroller.panGestureRecognizer }

    // MARK: Geometry for the owner (screen terms)

    /// How far the newest row's bottom is under the near inset (0 at rest on the newest row; nil
    /// when the newest row is nowhere near).
    var distanceFromNewest: CGFloat? {
        guard let first = nodes.first, first.index == 0 else { return nil }
        if shortFits { return 0 }
        return nearInset - first.frame.minY
    }

    /// Whether every row is shown and they do not fill the viewport.
    private var shortFits: Bool {
        guard let first = nodes.first, let last = nodes.last, first.index == 0, last.index == items.count - 1 else { return false }
        return last.frame.maxY - first.frame.minY <= bounds.height - nearInset - farInset + 0.5
    }

    /// The row's frame in this view's own (upright) coordinates, if it has a view.
    func frame(of id: String) -> CGRect? {
        guard let node = nodes.first(where: { $0.item.id == id }) else { return nil }
        return CGRect(x: 0, y: bounds.height - node.frame.maxY, width: bounds.width, height: node.frame.height)
    }

    /// The ids of the rows with views, oldest (top of the screen) first, with their upright frames.
    func loadedRows() -> [(id: String, frame: CGRect)] {
        nodes.reversed().map { ($0.item.id, CGRect(x: 0, y: bounds.height - $0.frame.maxY, width: bounds.width, height: $0.frame.height)) }
    }

    /// The indices of the rows with views (0 is the newest).
    var loadedRange: ClosedRange<Int>? {
        guard let first = nodes.first, let last = nodes.last else { return nil }
        return first.index...last.index
    }

    func content(of id: String) -> UIView? { nodes.first { $0.item.id == id }?.content }

    /// The space the rows with views take, top of the newest to bottom of the oldest (the bench).
    var loadedHeight: CGFloat { (nodes.last?.frame.maxY ?? 0) - (nodes.first?.frame.minY ?? 0) }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        // A layout pass from inside a change (a row measured in its cell lays its ancestors out):
        // the size is taken once that change is done.
        guard !working else {
            layoutDeferred = true
            return
        }
        UIView.performWithoutAnimation {
            apply(items: items, version: itemsVersion, anchor: .automatic, animation: nil)
        }
    }

    /// A change (`apply`, a scroll step) is running: nothing starts another inside it.
    private var working = false
    private var layoutDeferred = false

    /// Takes the view's size. True when the width changed (every row is laid out again).
    private func takeSize() -> Bool {
        guard bounds.size != laidOutSize else { return false }
        let widthChanged = bounds.width != laidOutSize.width
        laidOutSize = bounds.size
        flip.bounds = CGRect(origin: .zero, size: bounds.size)
        flip.center = CGPoint(x: bounds.midX, y: bounds.midY)
        rowsView.bounds.size = bounds.size
        rowsView.center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
        ignoresScroll = true
        scroller.frame = flip.bounds
        ignoresScroll = false
        return widthChanged && bounds.width > 0
    }

    private func endWork() {
        working = false
        onApplied?()
        if layoutDeferred {
            layoutDeferred = false
            setNeedsLayout()
        }
    }

    // MARK: Changes

    /// Sets the insets (the composer's side and the header's side, in points from each edge).
    func setInsets(near: CGFloat, far: CGFloat, animation: TGListAnimation?) {
        guard abs(near - nearInset) > 0.01 || abs(far - farInset) > 0.01 else { return }
        apply(items: items, version: itemsVersion, anchor: .automatic, animation: animation, insets: (near, far))
    }

    /// The one way the list changes: new rows, new insets, a scroll to a row, or all at once
    /// (Telegram's `transaction`). `version` changes when the rows' ids or order did.
    func apply(items newItems: [TGListItem], version: Int, anchor: TGListAnchor, animation: TGListAnimation?,
               insets: (near: CGFloat, far: CGFloat)? = nil, relayout: Bool = false) {
        guard !working else {
            // Asked from inside another change: the rows and insets are kept for the next one.
            if let insets {
                nearInset = insets.near
                farInset = insets.far
            }
            layoutDeferred = true
            laidOutSize = .zero
            return
        }
        working = true
        defer { endWork() }
        var relayout = relayout
        if takeSize() {
            onWidthChange?()
            relayout = true
        }
        let start = CACurrentMediaTime()
        defer {
            applies += 1
            maxApplySeconds = max(maxApplySeconds, CACurrentMediaTime() - start)
        }
        let oldNear = nearInset
        if let insets {
            nearInset = insets.near
            farInset = insets.far
        }
        let orderChanged = version != itemsVersion || newItems.count != items.count
        items = newItems
        itemsVersion = version
        if orderChanged {
            indexByID.removeAll(keepingCapacity: true)
            for (index, item) in newItems.enumerated() { indexByID[item.id] = index }
        }
        guard bounds.width > 0, bounds.height > 0 else { return }
        let tracking = scroller.isTracking
        // The composer's edge moved: what sits on it rides it, unless a finger holds the rows.
        let nearDelta = tracking ? 0 : nearInset - oldNear
        let old = nodes
        var oldFrames: [ObjectIdentifier: CGRect] = [:]
        var reuse: [String: Node] = [:]
        for node in old {
            oldFrames[ObjectIdentifier(node)] = node.frame
            reuse[node.item.id] = node
        }
        guard !newItems.isEmpty else {
            for node in old { recycle(node) }
            nodes = []
            positioned = false
            updateScroller()
            return
        }
        // What stays still.
        var anchorIndex = 0
        var anchorNear: CGFloat? = nearInset
        var anchorFar: CGFloat?
        var jump = false
        // The reader is on the newest row (or the rows do not fill the screen yet): it stays on the near inset.
        var followsNewest = false
        let newCount = newItems.count
        func surviving(_ node: Node) -> Int? { orderChanged ? indexByID[node.item.id] : (node.index < newCount ? node.index : nil) }
        func hold(_ node: Node, index: Int, far: Bool) {
            anchorIndex = index
            if far {
                anchorNear = nil
                anchorFar = node.frame.maxY + nearDelta
            } else {
                anchorNear = node.frame.minY + nearDelta
                anchorFar = nil
            }
        }
        func holdVisible() {
            let survivors = old.compactMap { node in surviving(node).map { (node, $0) } }
            if let seen = survivors.first(where: { $0.0.frame.minY >= oldNear - 0.5 }) {
                hold(seen.0, index: seen.1, far: false)
            } else if let any = survivors.first {
                hold(any.0, index: any.1, far: true)
            }
        }
        switch anchor {
        case .newest:
            jump = positioned
            followsNewest = true
            stopScrolling()
        case .row(let id, let fromFar):
            if let index = indexByID[id] {
                anchorIndex = index
                anchorNear = nil
                anchorFar = bounds.height - farInset - fromFar
                jump = positioned
                stopScrolling()
            } else {
                holdVisible()
            }
        case .rowFarEdge(let id):
            if let node = reuse[id], let index = surviving(node) {
                hold(node, index: index, far: true)
            } else {
                holdVisible()
            }
        case .automatic:
            guard positioned, let first = old.first else { break }
            let moving = tracking || scroller.isDecelerating
            if first.index == 0, !moving, first.frame.minY >= oldNear - followSlack {
                followsNewest = true
                if first.frame.minY > oldNear + 0.5, let last = old.last, last.index == itemsCountBefore(old) - 1,
                   let index = surviving(last) {
                    // Short content resting under the header grows toward the composer.
                    hold(last, index: index, far: true)
                } else {
                    anchorIndex = 0
                    anchorNear = nearInset
                }
            } else {
                holdVisible()
            }
        }
        anchorIndex = min(max(anchorIndex, 0), newItems.count - 1)
        // The rows around the anchor, at their exact heights.
        let width = bounds.width
        func make(_ index: Int) -> Node {
            let item = newItems[index]
            let node = reuse.removeValue(forKey: item.id) ?? Node(item: item)
            node.item = item
            node.index = index
            node.frame.size = CGSize(width: width, height: max(1, item.height(width: width)))
            node.frame.origin.x = 0
            return node
        }
        let first = make(anchorIndex)
        first.frame.origin.y = anchorNear ?? ((anchorFar ?? nearInset) - first.frame.height)
        var window = [first]
        extend(&window, make: make)
        settle(&window, make: make, snaps: !(tracking || scroller.isDecelerating) || jump, followsNewest: followsNewest)
        // Draw them.
        for node in window {
            let size = node.frame.size
            if node.content == nil {
                let content = node.item.makeContent(size: size)
                content.transform = CGAffineTransform(rotationAngle: .pi)
                node.content = content
                node.view.addSubview(content)
                node.appliedRevision = node.item.revision
                node.appliedSize = size
                nodesMade += 1
            } else if node.appliedRevision != node.item.revision || node.appliedSize != size || relayout, let content = node.content {
                node.item.update(content, size: size)
                node.appliedRevision = node.item.revision
                node.appliedSize = size
            }
            if node.view.superview == nil { rowsView.addSubview(node.view) }
        }
        let dropped = Array(reuse.values)
        nodes = window
        // Show the move.
        let animated = animation != nil && positioned && self.window != nil && !UIAccessibility.isReduceMotionEnabled
        let viewport = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        var deltas: [CGFloat] = []
        if animated {
            for node in window {
                guard let was = oldFrames[ObjectIdentifier(node)] else { continue }
                guard was.intersects(viewport) || node.frame.intersects(viewport) else { continue }
                deltas.append(was.maxY - node.frame.maxY)
            }
        }
        let uniform = deltas.first.map { first in deltas.allSatisfy { abs($0 - first) < 0.5 } } ?? false
        if animated, let animation, uniform || (deltas.isEmpty && jump && !old.isEmpty) {
            // Every row the reader sees moves by the same amount: one animation on the container.
            var shift = deltas.first ?? 0
            let carried = window.first { oldFrames[ObjectIdentifier($0)] != nil }
            if deltas.isEmpty, let carried, let was = oldFrames[ObjectIdentifier(carried)] {
                // Rows shown before and after, none of them on screen: the move is theirs.
                shift = was.maxY - carried.frame.maxY
            } else if deltas.isEmpty, let oldFirst = old.first, let oldLast = old.last, let newFirst = window.first, let newLast = window.last {
                // A jump past every row shown: the old rows leave next to the new ones.
                let wasFirst = oldFrames[ObjectIdentifier(oldFirst)] ?? oldFirst.frame
                let wasLast = oldFrames[ObjectIdentifier(oldLast)] ?? oldLast.frame
                shift = oldFirst.index > newLast.index ? wasFirst.minY - newLast.frame.maxY : wasLast.maxY - newFirst.frame.minY
            }
            UIView.performWithoutAnimation {
                if abs(shift) > 0.5, !dropped.isEmpty { clearGhosts() }
                for node in window { place(node) }
                for node in dropped {
                    let was = oldFrames[ObjectIdentifier(node)] ?? node.frame
                    guard abs(shift) > 0.5, ghosts.count < 80 else {
                        recycle(node)
                        continue
                    }
                    node.frame = was.offsetBy(dx: 0, dy: -shift)
                    place(node)
                    ghosts.append(node)
                }
                if abs(shift) > 0.5 { rowsView.bounds.origin.y -= shift }
            }
            if abs(shift) > 0.5 {
                let leaving = ghosts
                run(animation) {
                    self.rowsView.bounds.origin.y += shift
                } completion: { [weak self] in
                    self?.clearGhosts(only: leaving)
                }
            }
        } else if animated, let animation, !deltas.isEmpty {
            // Rows move by different amounts (a row opened or closed between them): each animates.
            UIView.performWithoutAnimation {
                for (position, node) in window.enumerated() where oldFrames[ObjectIdentifier(node)] == nil {
                    // A new row starts displaced as the row next to it is.
                    var neighbour: CGFloat = 0
                    if let older = window[(position + 1)...].first(where: { oldFrames[ObjectIdentifier($0)] != nil }),
                       let was = oldFrames[ObjectIdentifier(older)] {
                        neighbour = was.minY - older.frame.minY
                    } else if let newer = window[..<position].last(where: { oldFrames[ObjectIdentifier($0)] != nil }),
                              let was = oldFrames[ObjectIdentifier(newer)] {
                        neighbour = was.maxY - newer.frame.maxY
                    }
                    let final = node.frame
                    node.frame = final.offsetBy(dx: 0, dy: neighbour)
                    place(node)
                    node.frame = final
                }
                for node in window {
                    guard let was = oldFrames[ObjectIdentifier(node)], let content = node.content else { continue }
                    // The content is at its new size at once, held on the row's far edge as it was.
                    content.bounds.size = node.frame.size
                    content.center = CGPoint(x: node.frame.width / 2, y: was.height - node.frame.height / 2)
                }
                for node in dropped { recycle(node) }
            }
            run(animation) {
                for node in window { self.place(node) }
            } completion: {}
        } else {
            UIView.performWithoutAnimation {
                for node in window { place(node) }
                for node in dropped { recycle(node) }
            }
        }
        positioned = true
        updateScroller()
        reportRange()
    }

    private func itemsCountBefore(_ old: [Node]) -> Int { (old.last?.index ?? -1) + 1 == lastItemCount ? lastItemCount : -1 }
    /// The row count the nodes were last laid out for (short content: whether the oldest row shown is the last).
    private var lastItemCount = 0

    private func place(_ node: Node) {
        node.view.frame = node.frame
        if let content = node.content {
            content.bounds.size = node.frame.size
            content.center = CGPoint(x: node.frame.width / 2, y: node.frame.height / 2)
        }
    }

    private func run(_ animation: TGListAnimation, _ changes: @escaping () -> Void, completion: @escaping () -> Void) {
        switch animation {
        case .inherited:
            let duration = UIView.inheritedAnimationDuration
            changes()
            if duration > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + duration) { completion() }
            } else {
                completion()
            }
        case .spring(let duration):
            UIView.animate(springDuration: duration, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: changes) { _ in completion() }
        case .curve(let duration, let options):
            UIView.animate(withDuration: duration, delay: 0, options: options.union([.allowUserInteraction, .beginFromCurrentState]),
                           animations: changes) { _ in completion() }
        }
    }

    private func recycle(_ node: Node) {
        node.view.removeFromSuperview()
        if let content = node.content {
            content.removeFromSuperview()
            content.transform = .identity
            node.item.recycle(content)
        }
        node.content = nil
    }

    private func clearGhosts(only: [Node]? = nil) {
        guard !ghosts.isEmpty else { return }
        let leaving = only ?? ghosts
        for node in leaving where ghosts.contains(where: { $0 === node }) { recycle(node) }
        ghosts.removeAll { ghost in leaving.contains { $0 === ghost } }
    }

    // MARK: The window of rows

    private func extend(_ window: inout [Node], make: (Int) -> Node) {
        let limit = bounds.height + preload
        var newer: [Node] = []
        var edge = window[0].frame.minY
        var index = window[0].index - 1
        while index >= 0, edge > -preload {
            let node = make(index)
            node.frame.origin.y = edge - node.frame.height
            edge = node.frame.minY
            newer.append(node)
            index -= 1
        }
        if !newer.isEmpty { window.insert(contentsOf: newer.reversed(), at: 0) }
        while let last = window.last, last.index < items.count - 1, last.frame.maxY < limit {
            let node = make(last.index + 1)
            node.frame.origin.y = last.frame.maxY
            window.append(node)
        }
    }

    /// Rows well past the viewport lose their views (never the last one left).
    private func trim(_ window: inout [Node]) -> [Node] {
        var removed: [Node] = []
        let slack = preload + 240
        while window.count > 1, let first = window.first, first.frame.maxY < -slack { removed.append(window.removeFirst()) }
        while window.count > 1, let last = window.last, last.frame.minY > bounds.height + slack { removed.append(window.removeLast()) }
        return removed
    }

    /// Keeps the ends on the insets: the newest row never rests above the near inset, the oldest
    /// never under the far one, and content shorter than the viewport rests at one end.
    private func settle(_ window: inout [Node], make: (Int) -> Node, snaps: Bool, followsNewest: Bool) {
        if snaps {
            for _ in 0..<3 {
                guard let first = window.first, let last = window.last else { break }
                let top = first.index == 0, bottom = last.index == items.count - 1
                let room = bounds.height - nearInset - farInset
                var shift: CGFloat = 0
                if top, bottom, last.frame.maxY - first.frame.minY <= room {
                    let rest = shortContentAtFar ? bounds.height - farInset - (last.frame.maxY - first.frame.minY) : nearInset
                    shift = rest - first.frame.minY
                } else if top, first.frame.minY > nearInset || followsNewest {
                    shift = nearInset - first.frame.minY
                } else if bottom, last.frame.maxY < bounds.height - farInset {
                    shift = bounds.height - farInset - last.frame.maxY
                }
                guard abs(shift) > 0.01 else { break }
                for node in window { node.frame.origin.y += shift }
                extend(&window, make: make)
            }
        }
        // Rows cut here were made for this pass only or come back through `reuse` as dropped.
        for node in trim(&window) where node.content != nil || node.view.superview != nil { pendingDrops.append(node) }
        lastItemCount = items.count
        flushDrops()
    }

    private var pendingDrops: [Node] = []
    private func flushDrops() {
        guard !pendingDrops.isEmpty else { return }
        let drops = pendingDrops
        pendingDrops = []
        UIView.performWithoutAnimation { for node in drops { recycle(node) } }
    }

    // MARK: Scrolling

    func stopScrolling() {
        guard scroller.isDecelerating || scroller.isDragging else { return }
        ignoresScroll = true
        scroller.setContentOffset(scroller.contentOffset, animated: false)
        ignoresScroll = false
        if scroller.isTracking {
            scroller.panGestureRecognizer.isEnabled = false
            scroller.panGestureRecognizer.isEnabled = true
        }
    }

    /// Ends the finger's drag (a text selection's handles take the touch).
    func cancelPan() {
        scroller.panGestureRecognizer.isEnabled = false
        scroller.panGestureRecognizer.isEnabled = true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !ignoresScroll, !working else { return }
        let delta = scrollView.contentOffset.y - lastOffset
        lastOffset = scrollView.contentOffset.y
        guard delta != 0, !nodes.isEmpty else { return }
        working = true
        defer { endWork() }
        clearGhosts()
        var reuse: [String: Node] = [:]
        let width = bounds.width
        func make(_ index: Int) -> Node {
            let item = items[index]
            let node = reuse.removeValue(forKey: item.id) ?? Node(item: item)
            node.index = index
            node.frame.size = CGSize(width: width, height: max(1, item.height(width: width)))
            return node
        }
        UIView.performWithoutAnimation {
            var window = nodes
            for node in window { node.frame.origin.y -= delta }
            let before = window.count
            extend(&window, make: make)
            let removed = trim(&window)
            nodes = window
            for node in nodes {
                if node.content == nil {
                    let content = node.item.makeContent(size: node.frame.size)
                    content.transform = CGAffineTransform(rotationAngle: .pi)
                    node.content = content
                    node.view.addSubview(content)
                    node.appliedRevision = node.item.revision
                    node.appliedSize = node.frame.size
                    rowsView.addSubview(node.view)
                    nodesMade += 1
                }
                place(node)
            }
            for node in removed { recycle(node) }
            if nodes.count != before || !removed.isEmpty { reportRange() }
        }
        updateScroller()
        onScroll?(scrollView.isTracking ? delta : nil)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { onBeginDragging?() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { onEndScrolling?() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { onEndScrolling?() }

    /// Writes the hidden scroll view's range and offset from where the rows are: the real range
    /// when both ends are shown (so each end rubber-bands), else a large one re-centred as the
    /// finger travels.
    private func updateScroller() {
        let height = bounds.height
        var size = CGSize(width: bounds.width, height: height)
        var offset: CGFloat = 0
        if let first = nodes.first, let last = nodes.last {
            let top = first.index == 0, bottom = last.index == items.count - 1
            let total = last.frame.maxY - first.frame.minY
            if top, bottom {
                if total <= height - nearInset - farInset + 0.5 {
                    let rest = shortContentAtFar ? height - farInset - total : nearInset
                    offset = rest - first.frame.minY
                } else {
                    size.height = total + nearInset + farInset
                    offset = nearInset - first.frame.minY
                }
            } else if top {
                size.height = Self.infinite * 2
                offset = nearInset - first.frame.minY
            } else if bottom {
                size.height = Self.infinite * 2
                offset = Self.infinite * 2 - height - (last.frame.maxY - (height - farInset))
            } else {
                size.height = Self.infinite * 2
                offset = scroller.contentOffset.y
                if abs(offset - Self.infinite) > Self.infinite / 2 { offset = Self.infinite }
            }
        }
        ignoresScroll = true
        if scroller.contentSize != size { scroller.contentSize = size }
        if abs(scroller.contentOffset.y - offset) > 0.001 { scroller.contentOffset = CGPoint(x: 0, y: offset) }
        lastOffset = scroller.contentOffset.y
        ignoresScroll = false
    }

    private var reportedRange: ClosedRange<Int>?
    private func reportRange() {
        guard let first = nodes.first, let last = nodes.last else { return }
        let range = first.index...last.index
        guard range != reportedRange else { return }
        reportedRange = range
        onLoadedRange?(range)
    }

    /// The range is told again after the next change (the rows were replaced).
    func forgetReportedRange() { reportedRange = nil }
}
#endif
