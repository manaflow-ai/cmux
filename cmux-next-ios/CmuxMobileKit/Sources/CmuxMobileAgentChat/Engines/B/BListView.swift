#if os(iOS)
import UIKit

/// What engine B's list asks of its owner for each row it places (`BTranscriptList`).
@MainActor
protocol BListSource: AnyObject {
    /// The node kind that draws the row now.
    func nodeKind(for id: String) -> BNodeKind
    /// What the row's node should show now; a node bound with another token is bound again.
    func token(for id: String) -> Int
    func makeNode(_ kind: BNodeKind) -> BRowNode
    /// Shows the row in the node (its frame is already set).
    func bind(_ node: BRowNode, id: String)
    /// The nodes are on screen this frame with nothing of their rows drawn: draw them now.
    func ensureDrawn(_ nodes: [BRowNode])
    /// The rows the list keeps nodes for changed (`range` into `BListView.index`).
    func bandChanged(_ range: Range<Int>)
    /// Applies heights that binding and drawing found this pass; true when any row moved.
    func flushPendingHeights() -> Bool
}

/// Engine B's list: a scroll view that places its rows by hand. Each row's frame is its top and height
/// from `index` (prefix sums, binary search); the list keeps a node only for the rows on screen and
/// `preload` points past each edge, and recycles the rest into pools by kind. A node that comes on screen
/// with nothing drawn is drawn on the spot (`BListSource.ensureDrawn`), so a fling never shows a blank
/// row: pixels drawn ahead off the main thread usually land first, and the spot draw is the fallback.
@MainActor
final class BListView: UIScrollView {
    let index = BLayoutIndex()
    weak var source: (any BListSource)?
    /// The rows' column (Text and Width's cap), centered.
    var columnWidth: CGFloat = 0 {
        didSet { if columnWidth != oldValue { setNeedsLayout() } }
    }
    /// Nodes on screen and in the preload band, by row id.
    private(set) var nodes: [String: BRowNode] = [:]
    private var pools: [BNodeKind: [BRowNode]] = [:]
    /// Regions (content coordinates) whose rows keep their nodes while something animates across
    /// them: a jump's spring, a disclosure's, the follow animation.
    private var holds: [Int: CGRect] = [:]
    private var nextHold = 0
    /// Where rows that appear during a disclosure's spring start from (their top before it).
    var spawnTops: [String: CGFloat] = [:]
    /// Telegram's list keeps 500 pt laid out past each edge (TARGETS.md).
    static let preload: CGFloat = 500
    static let poolLimit = 12
    private var lastBand: Range<Int>?
    var didLayout: (() -> Void)?
    /// Main-thread time placing and binding nodes (the bench's engine counters).
    private(set) var layoutMs: Double = 0
    private(set) var slowLayouts = 0

    /// The header's bottom: the system top edge effect needs the same boundary as the content.
    var edgeTopInset: CGFloat = 0 {
        didSet { if edgeTopInset != oldValue { safeAreaInsetsDidChange() } }
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = max(insets.top, edgeTopInset)
        return insets
    }

    // MARK: Holds

    /// Keeps the rows in `rect` (content coordinates) on nodes until `release(_:)`.
    func hold(_ rect: CGRect) -> Int {
        nextHold += 1
        holds[nextHold] = rect
        setNeedsLayout()
        return nextHold
    }

    func release(_ hold: Int) {
        holds[hold] = nil
        setNeedsLayout()
    }

    /// What shows now, in content coordinates (the model bounds: where the list is going).
    var visibleRect: CGRect { CGRect(x: 0, y: contentOffset.y, width: bounds.width, height: bounds.height) }

    /// What is drawn this frame, in content coordinates: the presentation bounds while Core Animation
    /// moves them (the keyboard's curve, a spring), else what shows.
    ///
    /// Only then: the presentation layer is the last committed frame, so right after an offset set with no
    /// animation (the first position at the bottom, a jump to the oldest row) it is still the old place,
    /// and its union with the new one spans every row between, each of them placed and drawn on the spot.
    var drawnRect: CGRect {
        guard Self.animatesBounds(layer), let presented = layer.presentation() else { return visibleRect }
        let bounds = presented.bounds
        return CGRect(x: 0, y: bounds.minY, width: bounds.width, height: bounds.height)
    }

    /// Core Animation moves the layer's bounds (UIKit animates `contentOffset` as `bounds` or `bounds.origin`).
    static func animatesBounds(_ layer: CALayer) -> Bool {
        layer.animationKeys()?.contains { $0.hasPrefix("bounds") } == true
    }

    /// Every row that must have its pixels: what shows, what is drawn mid-animation and the held rows.
    /// Spot draws fill this region and eviction measures from it, so a row drawn here is never dropped.
    var guardedRect: CGRect {
        holds.values.reduce(visibleRect.union(drawnRect)) { $0.union($1) }
    }

    /// `guardedRect` as of the last layout pass: what the store's distance reads (scheduling and
    /// eviction ask it once per row, and the presentation layer is not free to read that often).
    private(set) var lastGuardedRect: CGRect?

    // MARK: Layout

    func syncContentSize() {
        let size = CGSize(width: bounds.width, height: index.contentHeight)
        if contentSize != size { contentSize = size }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncContentSize()
        layoutNodes()
        didLayout?()
    }

    /// The row's frame in content coordinates.
    func frame(at row: Int) -> CGRect {
        let width = columnWidth > 0 ? min(columnWidth, bounds.width) : bounds.width
        let x = ((bounds.width - width) / 2).rounded()
        return CGRect(x: x, y: index.top(at: row), width: width, height: index.height(at: row))
    }

    /// Places the nodes for the rows in the band: new nodes from the pools, rows that left go back.
    func layoutNodes() {
        let started = CACurrentMediaTime()
        defer {
            let ms = (CACurrentMediaTime() - started) * 1000
            layoutMs += ms
            if ms > 8 { slowLayouts += 1 }
        }
        for _ in 0..<4 {
            placeNodes()
            guard source?.flushPendingHeights() == true else { return }
        }
    }

    private func placeNodes() {
        guard let source, bounds.height > 0, bounds.width > 0 else { return }
        let visible = visibleRect.union(drawnRect)
        let margin = max(Self.preload, bounds.height * 0.6)
        var band = index.rows(from: visible.minY - margin, to: visible.maxY + margin)
        var wanted = IndexSet(integersIn: band)
        let guarded = guardedRect
        lastGuardedRect = guarded
        for rect in holds.values {
            let rows = index.rows(from: rect.minY, to: rect.maxY)
            wanted.insert(integersIn: rows)
            band = min(band.lowerBound, rows.lowerBound)..<max(band.upperBound, rows.upperBound)
        }
        var ids = Set<String>()
        for row in wanted where row < index.count { ids.insert(index.ids[row]) }
        for (id, node) in nodes where !ids.contains(id) { recycle(node) }
        for row in wanted where row < index.count {
            let id = index.ids[row]
            let kind = source.nodeKind(for: id)
            var node = nodes[id]
            if let existing = node, existing.kind != kind {
                recycle(existing)
                node = nil
            }
            let frame = frame(at: row)
            if let node {
                if node.frame != frame { node.frame = frame }
                if node.token != source.token(for: id) { source.bind(node, id: id) }
            } else {
                let fresh = dequeue(kind)
                UIView.performWithoutAnimation {
                    var start = frame
                    if let top = spawnTops[id] { start.origin.y = top }
                    fresh.frame = start
                    fresh.isHidden = false
                    fresh.rowID = id
                    source.bind(fresh, id: id)
                }
                nodes[id] = fresh
                if fresh.frame != frame { fresh.frame = frame }
            }
        }
        // Nothing on screen goes without its pixels.
        let blank = nodes.values.filter { !$0.hasContents && $0.frame.intersects(guarded) }
        if !blank.isEmpty { source.ensureDrawn(blank) }
        if lastBand != band {
            lastBand = band
            source.bandChanged(band)
        }
    }

    private func dequeue(_ kind: BNodeKind) -> BRowNode {
        if let node = pools[kind]?.popLast() { return node }
        let node = source?.makeNode(kind) ?? BRowNode(kind: kind)
        // Under the scroll indicators.
        insertSubview(node, at: 0)
        return node
    }

    private func recycle(_ node: BRowNode) {
        if let id = node.rowID, nodes[id] === node { nodes[id] = nil }
        node.layer.removeAllAnimations()
        node.prepareForReuse()
        node.isHidden = true
        if pools[node.kind, default: []].count < Self.poolLimit {
            pools[node.kind, default: []].append(node)
        } else {
            node.removeFromSuperview()
        }
    }

    /// Drops every node (a new store, a new width): the next pass binds fresh ones.
    func recycleAll() {
        for node in nodes.values { recycle(node) }
        lastBand = nil
        setNeedsLayout()
    }

    func node(for id: String) -> BRowNode? { nodes[id] }

    /// The rows on screen, top first (VoiceOver walks the nodes in reading order).
    override var accessibilityElements: [Any]? {
        get {
            let visible = visibleRect.insetBy(dx: 0, dy: -bounds.height)
            return nodes.values.filter { !$0.isHidden && $0.frame.intersects(visible) }.sorted { $0.frame.minY < $1.frame.minY }
        }
        set {}
    }
}
#endif
