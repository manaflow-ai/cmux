import AppKit
import CmuxVisibleRows

/// The menu's rows, each a shared ``PopupRowView`` (a check column, the title, the shortcut);
/// separators as hairlines. The page owns the one highlight: the pointer reports it (`onHover`).
/// Only the rows in and around the viewport (one viewport above and below) have views; an
/// unchanged row keeps its view across updates.
final class WebPopupRows: NSView {
    private struct BandRangeKey: Equatable {
        let itemsRevision: Int
        let start: Int
        let end: Int
    }

    private let onPick: (String) -> Void
    private let onHover: (String) -> Void
    private var items: [WebPopupHost.Item] = []
    private var itemsRevision = 0
    /// Each item's top; the last entry is the list's bottom.
    private var tops: [CGFloat] = []
    /// Row views alive, by item index.
    private(set) var mounted: [Int: (item: WebPopupHost.Item, view: NSView)] = [:]
    private(set) var itemCount = 0
    private var indexByID: [String: Int] = [:]
    private var hasDuplicateIDs = false
    private var highlighted: String?
    private let style = PopupStyle.standard
    private static let separatorHeight: CGFloat = 9
    private var appliedBandRange: BandRangeKey?
    var realizeApplyCount = 0
    /// The rows' work, for the visible-rows contract (NativePopupVisibleRowsTests).
    let listWork = ListWorkMeter()

    init(onPick: @escaping (String) -> Void, onHover: @escaping (String) -> Void) {
        self.onPick = onPick
        self.onHover = onHover
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    nonisolated override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var contentHeight: CGFloat { 2 * style.padding + (tops.last ?? 0) }

    func update(_ items: [WebPopupHost.Item], highlighted: String?) {
        // The page sends every item each time: comparing them reads each one (no views).
        listWork.walked(items.count)
        let itemsChanged = self.items.isEmpty != items.isEmpty || items != self.items
        if itemsChanged {
            rebuild(items)
        }
        let previousHighlighted = self.highlighted
        let highlightChanged = previousHighlighted != highlighted
        self.highlighted = highlighted
        if itemsChanged {
            paintHighlight()
        } else if highlightChanged {
            updateHighlight(from: previousHighlighted, to: highlighted)
        }
        let targetSize = NSSize(width: superview?.bounds.width ?? frame.width, height: contentHeight)
        let sizeChanged = frame.size != targetSize
        if sizeChanged { setFrameSize(targetSize) }
        if itemsChanged || sizeChanged {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        if highlightChanged || itemsChanged { scrollToHighlight() }
    }

    /// Takes the new items; a mounted row whose item did not change keeps its view.
    private func rebuild(_ items: [WebPopupHost.Item]) {
        self.items = items
        itemsRevision &+= 1
        appliedBandRange = nil
        listWork.walked(items.count)
        var nonSeparatorCount = 0
        hasDuplicateIDs = false
        indexByID.removeAll(keepingCapacity: true)
        indexByID.reserveCapacity(items.count)
        tops.removeAll(keepingCapacity: true)
        tops.reserveCapacity(items.count + 1)
        var y: CGFloat = 0
        for (index, item) in items.enumerated() {
            if !item.separator { nonSeparatorCount += 1 }
            if indexByID[item.id] == nil {
                indexByID[item.id] = index
            } else {
                hasDuplicateIDs = true
            }
            tops.append(y)
            y += item.separator ? Self.separatorHeight : style.rowHeight
        }
        tops.append(y)
        itemCount = nonSeparatorCount
        for (index, entry) in mounted where !items.indices.contains(index) || items[index] != entry.item {
            entry.view.removeFromSuperview()
            mounted[index] = nil
        }
        realizeVisibleRows()
    }

    private func makeRow(_ item: WebPopupHost.Item) -> NSView {
        listWork.configured()
        guard !item.separator else { return WebPopupSeparator() }
        var layout = PopupRowView.Layout()
        layout.leadingColumn = 15
        layout.hoverFills = false
        let row = PopupRowView(leading: PopupRowView.checkMark(item.checked), title: item.label,
                               trailing: item.shortcut.flatMap { $0.isEmpty ? nil : PopupRowView.shortcut($0) },
                               layout: layout)
        row.isEnabled = !item.disabled
        // The page keeps its own menu for accessibility.
        row.hideFromAccessibility()
        row.onHover = { [weak self] in self?.hovered(item.id) }
        row.onActivate = { [weak self] in self?.onPick(item.id) }
        row.isHighlighted = item.id == highlighted
        return row
    }

    /// Draws the highlight on the rows whose state changed: the one that had it and the one that has it.
    private func paintHighlight() {
        for (_, entry) in mounted {
            guard let row = entry.view as? PopupRowView, row.isHighlighted != (entry.item.id == highlighted) else { continue }
            row.isHighlighted.toggle()
            listWork.configured()
        }
    }

    /// O(1) highlight transition between two IDs when the item list itself did not change.
    private func updateHighlight(from previous: String?, to next: String?) {
        guard !hasDuplicateIDs else { paintHighlight(); return }
        if let previous, let index = indexByID[previous],
           let row = mounted[index]?.view as? PopupRowView, row.isHighlighted {
            row.isHighlighted = false
            listWork.configured()
        }
        if let next, let index = indexByID[next],
           let row = mounted[index]?.view as? PopupRowView, !row.isHighlighted {
            row.isHighlighted = true
            listWork.configured()
        }
    }

    private func hovered(_ id: String) {
        guard id != highlighted else { return }
        let previous = highlighted
        highlighted = id
        updateHighlight(from: previous, to: id)
        onHover(id)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        autoresizingMask = [.width]
    }

    override func layout() {
        super.layout()
        for (index, entry) in mounted { place(entry.view, index) }
        realizeVisibleRows()
    }

    private func frame(_ index: Int) -> CGRect {
        CGRect(x: style.padding, y: style.padding + tops[index], width: max(0, bounds.width - 2 * style.padding),
               height: tops[index + 1] - tops[index])
    }

    private func place(_ view: NSView, _ index: Int) {
        let frame = frame(index)
        guard view.frame != frame else { return }
        view.frame = frame
        listWork.laidOut()
    }

    /// The band rows are drawn in: the viewport and one viewport each side; every row when
    /// nothing scrolls them.
    private var band: NSRect {
        guard let scroll = enclosingScrollView, scroll.documentView === self else { return bounds }
        let visible = scroll.documentVisibleRect
        return visible.insetBy(dx: 0, dy: -visible.height)
    }

    /// Mounts the rows in the band and drops the rows that left it.
    private func realizeVisibleRows() {
        guard !items.isEmpty else {
            if !mounted.isEmpty {
                mounted.values.forEach { $0.view.removeFromSuperview() }
                mounted = [:]
            }
            appliedBandRange = nil
            return
        }
        let band = band.offsetBy(dx: 0, dy: -style.padding)
        var low = 0, high = items.count
        while low < high {
            let mid = (low + high) / 2
            if tops[mid + 1] <= band.minY { low = mid + 1 } else { high = mid }
        }
        let start = low
        var end = start
        while end < items.count, tops[end] < band.maxY { end += 1 }
        let rangeKey = BandRangeKey(itemsRevision: itemsRevision, start: start, end: end)
        guard appliedBandRange != rangeKey else { return }
        appliedBandRange = rangeKey
        realizeApplyCount += 1

        for (index, entry) in mounted where index < start || index >= end {
            entry.view.removeFromSuperview()
            mounted[index] = nil
        }
        var added = false
        for index in start..<end where mounted[index] == nil {
            let view = makeRow(items[index])
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
            mounted[index] = (items[index], view)
            place(view, index)
            added = true
        }
        if added {
            // Reading order: top to bottom.
            let ordered = mounted.keys.sorted().compactMap { mounted[$0]?.view }
            if !zip(subviews, ordered).allSatisfy({ $0 === $1 }) || subviews.count != ordered.count { subviews = ordered }
        }
    }

    private func scrollToHighlight() {
        guard let highlighted, let index = indexByID[highlighted] else { return }
        scrollToVisible(frame(index))
    }
}

/// A hairline between groups of a page menu's rows.
private final class WebPopupSeparator: NSView {
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        performWithTheme {
            ctx.setFillColor(Palette.separator.cgColor)
            ctx.fill(CGRect(x: 6, y: bounds.midY.rounded(.down), width: max(0, bounds.width - 12), height: 1))
        }
    }
}

extension WebPopupRows: PopupViewportFollowing, VisibleRowsList {
    var rowViewsAlive: Int { mounted.count }
    func viewportDidChange() { realizeVisibleRows() }
}
