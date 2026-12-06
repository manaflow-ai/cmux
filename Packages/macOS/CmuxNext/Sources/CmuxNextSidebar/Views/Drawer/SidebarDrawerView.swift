public import AppKit
import CmuxNextDesign

/// The swipe-in left sidebar drawer: a vertical mode rail on the leading edge beside the active
/// mode's searchable detail panel.
public final class SidebarDrawerView: NSView {
    public var onSelectMode: ((SidebarDrawerMode) -> Void)? {
        get { railView.onSelectMode }
        set { railView.onSelectMode = newValue }
    }

    public var onClose: (() -> Void)? {
        get { railView.onClose }
        set { railView.onClose = newValue }
    }

    public var onAction: ((SidebarDrawerAction) -> Void)? {
        get { detailView.onAction }
        set { detailView.onAction = newValue }
    }

    var onHorizontalScroll: ((ProfileSwipeTracker.Phase, CGFloat, TimeInterval) -> Void)? {
        didSet {
            railView.onHorizontalScroll = onHorizontalScroll
            detailView.onHorizontalScroll = onHorizontalScroll
        }
    }

    public var titlebarHeight: CGFloat = Metrics.titlebarHeight {
        didSet {
            guard oldValue != titlebarHeight else { return }
            railView.titlebarHeight = titlebarHeight
            detailView.titlebarHeight = titlebarHeight
            needsLayout = true
        }
    }

    /// Side the sidebar sits on: on a right-hand sidebar, the rail mirrors to the trailing edge.
    public var side: SidebarSide = .left {
        didSet { if oldValue != side { needsLayout = true } }
    }

    let railView = SidebarDrawerRailView()
    let detailView = SidebarDrawerDetailView()

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(railView)
        addSubview(detailView)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override public var isFlipped: Bool { true }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public func show(mode: SidebarDrawerMode, content: SidebarDrawerContent) {
        railView.configure(selected: mode, content: content)
        detailView.show(mode: mode, content: content)
    }

    public func focusSearch() {
        detailView.focusSearch()
    }

    override public func layout() {
        super.layout()
        let b = bounds
        let railW = min(SidebarDrawerState.railWidth, max(60, b.width * 0.25))
        let detailW = max(0, b.width - railW)
        if side == .left {
            railView.frame = NSRect(x: 0, y: 0, width: railW, height: b.height)
            detailView.frame = NSRect(x: railW, y: 0, width: detailW, height: b.height)
        } else {
            detailView.frame = NSRect(x: 0, y: 0, width: detailW, height: b.height)
            railView.frame = NSRect(x: detailW, y: 0, width: railW, height: b.height)
        }
    }

    override public func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            if !detailView.clearSearchIfNeeded() { onClose?() }
            return
        }
        super.keyDown(with: event)
    }
}

extension SidebarDrawerView: TitlebarPressDeciding {
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress {
        let point = convert(windowPoint, from: nil)
        return point.y < titlebarHeight ? .movesWindow : .staysPut
    }
}
