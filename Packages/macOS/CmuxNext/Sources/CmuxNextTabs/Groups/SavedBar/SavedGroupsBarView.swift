public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation
import QuartzCore

/// A compact row of saved group chips (the saved tab groups bar).
/// One view; chips are CALayers in one content layer that scrolls
/// horizontally (trackpad or wheel) when the chips overflow. Click reopens a
/// group; right-click asks `contextMenuProvider` with `.savedGroup(id)`.
public final class SavedGroupsBarView: NSView {
    private struct SyncKey: Equatable {
        let groups: [SavedTabGroupItem]
        let metrics: TabStripMetrics
        let font: NSFont
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let scale: CGFloat
        let order: [TabGroupID]
        let padding: CGFloat
        let space1: CGFloat
        let slotWidths: [CGFloat]
    }

    private struct ScrollKey: Equatable {
        let bounds: CGRect
        let scrollOffset: CGFloat
        let order: [TabGroupID]
    }

    public static var preferredHeight: CGFloat { Metrics.controlHeight }

    public let model: SavedGroupsBarModel
    public var contextMenuProvider: TabContextMenuProvider?

    private var chips: [TabGroupID: TabGroupChipCell] = [:]
    private var order: [TabGroupID] = []
    private var hovered: TabGroupID?
    private var pressed: TabGroupID?
    private var observation: Task<Void, Never>?
    private var tokenObservation: Task<Void, Never>?
    private var metrics = TabStripMetrics.standard
    /// Holds the chips; its bounds origin is the scroll offset.
    private static let contentActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "sublayers": NSNull()]
    private let contentLayer = CALayer()
    /// Width of all chips plus padding.
    private(set) var contentWidth: CGFloat = 0
    /// Horizontal scroll position, 0...maxScrollOffset.
    private(set) var scrollOffset: CGFloat = 0
    var maxScrollOffset: CGFloat { max(0, contentWidth - bounds.width) }
    private var appliedSyncKey: SyncKey?
    private var appliedLayoutKey: LayoutKey?
    private var appliedScrollKey: ScrollKey?
    var onSync: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onApplyScroll: (@MainActor () -> Void)?

    public init(model: SavedGroupsBarModel) {
        self.model = model
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: Self.preferredHeight))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.masksToBounds = true
        contentLayer.actions = Self.contentActions
        layer?.addSublayer(contentLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel(Strings.axSavedBar)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated public override var isFlipped: Bool { true }
    public override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.preferredHeight) }

    public override func accessibilityChildren() -> [Any]? {
        order.compactMap { chips[$0]?.accessibility }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            observation?.cancel()
            tokenObservation?.cancel()
            observation = nil
            tokenObservation = nil
            return
        }
        sync()
        guard observation == nil else { return }
        let model = model
        observation = Task { [weak self] in
            for await _ in ObservationStream({ model.groups }) {
                guard let self else { return }
                self.sync()
            }
        }
        tokenObservation = Task { [weak self] in
            for await snapshot in ObservationStream({ (TabStripMetrics(), GroupChipGlass.current) }) {
                guard let self else { return }
                for chip in self.chips.values { chip.look = snapshot.1 }
                if snapshot.0 != self.metrics { self.sync() }
            }
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let scope = themeScope
        for chip in chips.values { chip.themeScope = scope }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    func sync() {
        let nextMetrics = TabStripMetrics()
        let font = Typography.caption
        let groups = model.groups
        let key = SyncKey(groups: groups, metrics: nextMetrics, font: font)
        if appliedSyncKey == key { return }
        appliedSyncKey = key
        metrics = nextMetrics
        let ids = groups.map(\.id)
        for (id, chip) in chips where !ids.contains(id) {
            chip.layer.removeFromSuperlayer()
            chips[id] = nil
        }
        for saved in groups {
            let item = TabGroupItem(id: saved.id, name: saved.name, tint: saved.tint, icon: saved.icon)
            let chip = chips[saved.id] ?? makeChip(item, count: saved.tabCount)
            chip.update(group: item, memberCount: saved.tabCount)
            chip.metrics = metrics
            chip.font = font
        }
        order = ids
        appliedLayoutKey = nil
        appliedScrollKey = nil
        onSync?()
        needsLayout = true
    }

    private func makeChip(_ item: TabGroupItem, count: Int) -> TabGroupChipCell {
        let chip = TabGroupChipCell(group: item, memberCount: count)
        chip.alwaysShowsCount = true
        chip.themeScope = themeScope
        chip.accessibility.setAccessibilityParent(self)
        chip.accessibility.setAccessibilityRole(.button)
        let id = item.id
        chip.accessibility.onPress = { [weak self] in self?.model.send(.open(id)) }
        contentLayer.addSublayer(chip.layer)
        chips[id] = chip
        return chip
    }

    public override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let padding = metrics.stripHorizontalPadding
        let space1 = Metrics.space1
        var slotWidths: [CGFloat] = []
        slotWidths.reserveCapacity(order.count)
        for id in order {
            guard let chip = chips[id] else { continue }
            if chip.scale != scale { chip.scale = scale }
            slotWidths.append(chip.slotWidth)
        }
        let key = LayoutKey(
            size: bounds.size,
            scale: scale,
            order: order,
            padding: padding,
            space1: space1,
            slotWidths: slotWidths
        )
        if appliedLayoutKey == key { return }
        var x = padding
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var widthIndex = 0
        for id in order {
            guard let chip = chips[id] else { continue }
            let width = slotWidths[widthIndex]
            widthIndex += 1
            let frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            if chip.frame != frame { chip.frame = frame }
            x += width + space1
        }
        contentWidth = order.isEmpty ? 0 : x - space1 + padding
        scrollOffset = min(max(0, scrollOffset), maxScrollOffset)
        appliedScrollKey = nil
        applyScroll()
        CATransaction.commit()
        appliedLayoutKey = key
        onLayoutPass?()
    }

    /// Moves the content layer to `scrollOffset` and keeps accessibility
    /// frames in view coordinates.
    private func applyScroll() {
        let key = ScrollKey(bounds: bounds, scrollOffset: scrollOffset, order: order)
        if appliedScrollKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if contentLayer.frame != bounds { contentLayer.frame = bounds }
        let targetBounds = CGRect(x: scrollOffset, y: 0, width: bounds.width, height: bounds.height)
        if contentLayer.bounds != targetBounds { contentLayer.bounds = targetBounds }
        CATransaction.commit()
        for id in order {
            guard let chip = chips[id] else { continue }
            chip.accessibility.setAccessibilityFrameInParentSpace(chip.frame.offsetBy(dx: -scrollOffset, dy: 0))
        }
        appliedScrollKey = key
        onApplyScroll?()
    }

    /// Scrolls horizontally by `delta` points (positive reveals chips to the
    /// right). Returns false when the bar does not overflow.
    @discardableResult
    func scroll(by delta: CGFloat) -> Bool {
        guard maxScrollOffset > 0 else { return false }
        let offset = min(max(0, scrollOffset + delta), maxScrollOffset)
        guard offset != scrollOffset else { return true }
        scrollOffset = offset
        applyScroll()
        return true
    }

    public override func scrollWheel(with event: NSEvent) {
        // Trackpads scroll horizontally; a plain mouse wheel's vertical
        // motion scrolls the bar too, like the tab strip.
        var delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas { delta *= metrics.tabHeight / 2 }
        guard delta != 0, scroll(by: -delta) else { return super.scrollWheel(with: event) }
        if let window { setHovered(chip(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))) }
    }

    private func chip(at point: CGPoint) -> TabGroupID? {
        let content = CGPoint(x: point.x + scrollOffset, y: point.y)
        return order.first { id in chips[id].map { $0.frame.contains(content) } ?? false }
    }

    private func setHovered(_ id: TabGroupID?) {
        guard id != hovered else { return }
        if let hovered { chips[hovered]?.isHovered = false }
        hovered = id
        if let id { chips[id]?.isHovered = true }
    }

    public override func mouseMoved(with event: NSEvent) {
        setHovered(chip(at: convert(event.locationInWindow, from: nil)))
    }

    public override func mouseExited(with event: NSEvent) {
        setHovered(nil)
    }

    public override func mouseDown(with event: NSEvent) {
        pressed = chip(at: convert(event.locationInWindow, from: nil))
        if let pressed { chips[pressed]?.isPressed = true }
    }

    public override func mouseUp(with event: NSEvent) {
        guard let pressed else { return }
        chips[pressed]?.isPressed = false
        self.pressed = nil
        if chip(at: convert(event.locationInWindow, from: nil)) == pressed { model.send(.open(pressed)) }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        guard let id = chip(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return NSMenu.withoutSystemItems(contextMenuProvider?(.savedGroup(id)))
    }
}
