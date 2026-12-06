public import AppKit
public import CmuxNextDesign

/// The swipe-in left sidebar drawer: a vertical mode rail on the leading edge beside the active
/// mode's searchable detail panel.
public final class SidebarDrawerView: NSView {
    public var onSelectMode: ((SidebarDrawerMode) -> Void)? {
        get { railView.onSelectMode }
        set { railView.onSelectMode = newValue }
    }

    public var onClose: (() -> Void)? {
        get { railView.onClose }
        set {
            railView.onClose = newValue
            detailView.onClose = newValue
        }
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
        didSet {
            guard oldValue != side else { return }
            railView.side = side
            needsLayout = true
        }
    }

    let railView = SidebarDrawerRailView()
    let detailView = SidebarDrawerDetailView()
    private var swipeTracker = ProfileSwipeTracker()
    private var swiping = false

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
    override public var acceptsFirstResponder: Bool { true }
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

    override public func cancelOperation(_ sender: Any?) {
        if !detailView.clearSearchIfNeeded() { onClose?() }
    }

    override public func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }

    override public func scrollWheel(with event: NSEvent) {
        guard let onHorizontalScroll, event.hasPreciseScrollingDeltas,
              let phase = Self.phase(of: event) else {
            return super.scrollWheel(with: event)
        }
        _ = swipeTracker.feed(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY), phase: phase)
        if phase == .ended || phase == .momentum {
            if swiping { onHorizontalScroll(.ended, 0, event.timestamp) }
            swiping = false
        } else if swipeTracker.isHorizontal {
            onHorizontalScroll(swiping ? .changed : .began, event.scrollingDeltaX, event.timestamp)
            swiping = true
            return
        }
        super.scrollWheel(with: event)
    }

    private static func phase(of event: NSEvent) -> ProfileSwipeTracker.Phase? {
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.changed) { return .changed }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return .ended }
        return nil
    }
}

extension SidebarDrawerView: TitlebarPressDeciding {
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress {
        let point = convert(windowPoint, from: nil)
        return point.y < titlebarHeight ? .movesWindow : .staysPut
    }
}
