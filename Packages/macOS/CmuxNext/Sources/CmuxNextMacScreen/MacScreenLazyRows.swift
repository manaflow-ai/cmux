import AppKit
import CmuxNextDesign

/// Your Devices' rows, built only where the page shows them once the list is long (Leo 2026-11-29: "i seemed to
/// beachball extremely hard on the scren sharing screen like there were so many hosts and it just lagged
/// everything"). A fleet lists over a hundred hosts, and every presence or permission change draws the page again:
/// building every row's stacks and constraints each time held the main thread for over a second. A short list
/// builds all its rows in one stack, as it always did; a long one builds the rows in view and a margin around them,
/// and more as the page scrolls. The rows are the same views, so the page looks the same.
@MainActor
final class MacScreenLazyRows: NSView {
    /// One row: how to build it, and the kind whose rows share one height (so a row not built yet takes the
    /// height its kind measured, and the page's length is right before it scrolls there).
    struct Item {
        var kind: String
        var make: () -> NSView

        init(kind: String, make: @escaping () -> NSView) {
            self.kind = kind
            self.make = make
        }

        /// A row already built (a group or count line): its own kind.
        init(view: NSView) {
            kind = "view-\(ObjectIdentifier(view).hashValue)"
            make = { view }
        }
    }

    /// Up to this many rows build at once, in one stack.
    static let eagerLimit = 40
    /// The rows of each kind until one of them is measured (Settings Phase 1 58 pt row height).
    private static let estimate: CGFloat = 58

    /// `items` as one column of rows, with `separator()` between them when it is given. `paint` inks a row built
    /// later; `resized` tells the page its length changed.
    static func content(_ items: [Item], eager: Bool = false, separator: (() -> NSView)?, paint: @escaping (NSView) -> Void,
                        resized: @escaping () -> Void) -> NSView {
        guard items.count > eagerLimit, !eager else {
            let rows = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
            for (index, item) in items.enumerated() {
                MacScreenStack.addFullWidth(item.make(), to: rows)
                if index < items.count - 1, let separator { MacScreenStack.addFullWidth(separator(), to: rows) }
            }
            return rows
        }
        return MacScreenLazyRows(items, separator: separator, paint: paint, resized: resized)
    }

    private let items: [Item]
    private let separator: (() -> NSView)?
    private let paint: (NSView) -> Void
    private let resized: () -> Void
    /// The rows built so far, by index (a row and the separator under it).
    private var built: [Int: NSView] = [:]
    /// The measured height of each built row, and of each kind.
    private var heights: [Int: CGFloat] = [:]
    private var kindHeights: [String: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var filling = false

    private init(_ items: [Item], separator: (() -> NSView)?, paint: @escaping (NSView) -> Void, resized: @escaping () -> Void) {
        self.items = items
        self.separator = separator
        self.paint = paint
        self.resized = resized
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: items.indices.reduce(0) { $0 + height($1) })
    }

    private func height(_ index: Int) -> CGFloat {
        heights[index] ?? kindHeights[items[index].kind] ?? Self.estimate
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The page's clip tells the rows it scrolled (``scrollView()``): no notification observer per row list.
        (enclosingScrollView?.contentView as? Clip)?.scrolled = { [weak self] in self?.fill() }
        needsLayout = true
    }

    /// The page's scroll view: its clip calls the rows in it when it scrolls, so they build what comes into view.
    static func scrollView() -> OverlayScrollView {
        let scroll = OverlayScrollView()
        scroll.contentView = Clip()
        return scroll
    }

    /// A clip that says when what it shows moved (a scroll, live or programmatic) or resized (``ViewportClipView``).
    final class Clip: ViewportClipView {
        var scrolled: (() -> Void)?

        override func viewportDidChange() {
            super.viewportDidChange()
            scrolled?()
        }
    }

    override func layout() {
        super.layout()
        fill()
    }

    /// Builds the rows in view (and a margin) not built yet, frames every built row, and keeps what the person
    /// sees in place when a row above it measured other than its estimate.
    private func fill() {
        let width = bounds.width
        guard width > 0, !filling else { return }
        filling = true
        defer { filling = false }
        var grew = false
        if abs(width - measuredWidth) > 0.5 {
            measuredWidth = width
            kindHeights = [:]
            for (index, view) in built {
                view.removeFromSuperview()
                grew = remeasure(index, view) || grew
                addSubview(view)
            }
        }
        let visible = visibleRect
        let margin = max(240, visible.height / 2)
        let wanted = visible.insetBy(dx: 0, dy: -margin)
        var shift: CGFloat = 0
        var y: CGFloat = 0
        for index in items.indices {
            let before = height(index)
            if built[index] == nil, y + before >= wanted.minY, y <= wanted.maxY {
                let view = make(index)
                built[index] = view
                addSubview(view)
                let after = height(index)
                if after != before {
                    grew = true
                    if y + before <= visible.minY { shift += after - before }
                }
            }
            if let view = built[index] { view.frame = NSRect(x: 0, y: y, width: width, height: height(index)) }
            y += height(index)
        }
        guard grew else { return }
        invalidateIntrinsicContentSize()
        resized()
        if shift != 0, let clip = enclosingScrollView?.contentView {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + shift))
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// Row `index` and the separator under it, inked and measured at this width.
    private func make(_ index: Int) -> NSView {
        var view = items[index].make()
        if index < items.count - 1, let separator {
            let slot = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
            MacScreenStack.addFullWidth(view, to: slot)
            MacScreenStack.addFullWidth(separator(), to: slot)
            view = slot
        }
        paint(view)
        _ = remeasure(index, view)
        return view
    }

    /// Measures `view` (out of the rows) at this width, then leaves it framed by hand; true when its height is not
    /// what the page had for it.
    private func remeasure(_ index: Int, _ view: NSView) -> Bool {
        let old = height(index)
        view.translatesAutoresizingMaskIntoConstraints = false
        let width = view.widthAnchor.constraint(equalToConstant: measuredWidth)
        width.isActive = true
        let measured = ceil(view.fittingSize.height)
        width.isActive = false
        view.translatesAutoresizingMaskIntoConstraints = true
        heights[index] = measured
        kindHeights[items[index].kind] = kindHeights[items[index].kind] ?? measured
        return measured != old
    }
}
