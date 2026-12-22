// Pattern source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/MetalTranscriptView+iOS.swift
// (feat-cmux-next-metal-transcript): a CAMetalLayer under a transparent UIScrollView, so physics are UIKit's.
#if os(iOS)
import CmuxMetalListCore
import QuartzCore
import UIKit

/// The layer the list draws into, behind the scroll view.
private final class ListMetalLayerView: UIView {
    let metalLayer = CAMetalLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()
    }
}

/// The phone host: a CAMetalLayer under a transparent UIScrollView, so scrolling is UIKit's own (its physics, rubber
/// band, status-bar tap to top, VoiceOver's three-finger scroll) while every pixel of the list is Metal. Taps,
/// context menus with a per-row preview, long press and drag to reorder with autoscroll, rename through a native
/// UITextField the host overlays, VoiceOver (an element per visible row, custom rotors over every row) and Dynamic
/// Type (rows lay out again on a content size change). It never takes focus on its own.
public final class MetalListView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate,
    UIContextMenuInteractionDelegate {
    public let surface: ListSurface
    public var engine: ListLayoutEngine { surface.engine }
    public let scrollView = UIScrollView()

    // MARK: Host callbacks

    public var onSelect: ((_ rowID: String) -> Void)?
    public var onRegion: ((_ rowID: String, _ region: String) -> Void)?
    /// The menu for a long press on a row (nil: none). The preview is the row as drawn.
    public var contextMenu: ((_ rowID: String) -> UIMenu?)?
    /// Rename started: overlay a native UITextField at `textFrame` (this view's coordinates), call `endRename()`.
    public var onRename: ((_ rowID: String, _ textFrame: CGRect) -> Void)?
    public var renameFrameMoved: ((_ rowID: String, _ textFrame: CGRect) -> Void)?
    public var onAccessibilityAction: ((_ rowID: String, _ action: String) -> Void)?
    /// Runs on every display-link tick before drawing (a bench drives scrolling and updates from it).
    public var onTick: ((CADisplayLink) -> Void)? { didSet { if onTick != nil { startLink() } } }
    /// Whether a long press then a move lifts a draggable row (the context menu still shows for a still press).
    public var dragEnabled = true
    /// What VoiceOver calls the list.
    public var accessibilityListLabel = "List"

    private let metalView = ListMetalLayerView()
    private var link: CADisplayLink?
    private var idleTicks = 0
    private var lastTick: CFTimeInterval = 0
    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    /// Set while this view moves the scroll view itself, so the delegate does not read it as the person's scroll.
    private var settingOffset = false
    private var accessibilityCache: [UIAccessibilityElement]?
    private lazy var menuInteraction = UIContextMenuInteraction(delegate: self)
    private let longPress = UILongPressGestureRecognizer()
    private var longPressStart: (rowID: String, point: CGPoint)?

    /// `pipelines`: the host's shader cache (`ListPipelineCache`), made once at launch and shared by its lists.
    public init?(presenter: ListRowPresenter, motion: ListMotion = .default,
                 pipelines: ListPipelineCache = ListPipelineCache()) {
        guard let surface = ListSurface(presenter: presenter, motion: motion, scale: UIScreen.main.scale,
                                        pipelines: pipelines) else {
            return nil
        }
        self.surface = surface
        super.init(frame: .zero)
        addSubview(metalView)
        addSubview(scrollView)
        surface.symbolSource = iosSymbolImage
        surface.configure(metalView.metalLayer)
        surface.onFrame = { [weak self] _ in self?.frameDrawn() }
        engine.onNeedsDisplay = { [weak self] in self?.startLink() }
        engine.onGeometryChanged = { [weak self] in
            self?.syncScrollView()
            self?.accessibilityCache = nil
        }
        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.scrollsToTop = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)
        longPress.addTarget(self, action: #selector(longPressed(_:)))
        longPress.minimumPressDuration = 0.3
        longPress.allowableMovement = .greatestFiniteMagnitude
        longPress.delegate = self
        scrollView.addGestureRecognizer(longPress)
        scrollView.addInteraction(menuInteraction)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        scrollView.addGestureRecognizer(hover)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self,
                                 UITraitAccessibilityContrast.self, UITraitDisplayScale.self]) { (view: MetalListView, _) in
            view.updateAppearance()
        }
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override public var canBecomeFirstResponder: Bool { false }

    // MARK: Content

    public func apply(_ snapshot: ListSnapshot, animated: Bool) {
        touch()
        engine.apply(snapshot, animated: animated)
        syncScrollView()
        startLink()
    }

    /// Rows changed in place, by id (`ListLayoutEngine.update(rows:animated:)`): false when a row is not shown, and
    /// then nothing changed (apply a snapshot).
    @discardableResult
    public func update(rows: [ListRow], animated: Bool) -> Bool {
        touch()
        guard engine.update(rows: rows, animated: animated) else { return false }
        syncScrollView()
        startLink()
        return true
    }

    // MARK: System insets

    /// The scroll view takes its insets from the system (the bars, a navigation bar's search drawer) as a
    /// UICollectionView does, so the bar's scroll-edge look, its search drawer and the pull that reveals it follow
    /// the list. The engine draws the top one as room above the rows (`engine.contentInsetTop` = the system's top
    /// plus `extraTopInset`) and keeps its offsets from the top of that room; the host still sets
    /// `engine.contentInsetBottom` whole (the system's bottom included). Off: the scroll view has no insets.
    public var usesSystemInsets = false {
        didSet {
            scrollView.contentInsetAdjustmentBehavior = usesSystemInsets ? .automatic : .never
            systemInsetsChanged()
        }
    }

    /// Room under the system's top inset (a banner), with `usesSystemInsets`.
    public var extraTopInset: Double = 0 { didSet { systemInsetsChanged() } }

    private var systemTop: Double { usesSystemInsets ? Double(scrollView.adjustedContentInset.top) : 0 }
    private var systemBottom: Double { usesSystemInsets ? Double(scrollView.adjustedContentInset.bottom) : 0 }

    public func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        systemInsetsChanged()
    }

    private func systemInsetsChanged() {
        guard usesSystemInsets else { return }
        let top = systemTop + extraTopInset
        let resting = abs(engine.offset) < 0.5 && !scrollView.isTracking && !scrollView.isDecelerating
        if abs(engine.contentInsetTop - top) > 0.25 { engine.contentInsetTop = top }
        // A list resting at its top stays there as the insets change (the bars and a search drawer arriving), as a
        // UICollectionView's does: read from the offset UIKit had, the first insets put it under the drawer, which
        // then closed over a list too short to reopen it (the empty Workspaces screen had no Search). Else the
        // offset UIKit keeps (a drawer opening moves it by its height) is the engine's from the room's top.
        if !resting {
            settingOffset = true
            engine.setOffset(Double(scrollView.contentOffset.y) + systemTop)
            settingOffset = false
        }
        syncScrollView()
        setNeedsRedraw()
    }

    public func setSelection(_ ids: Set<String>, animated: Bool = true) {
        touch()
        engine.setSelection(ids, animated: animated)
        startLink()
    }

    @discardableResult
    public func scrollToRow(_ id: String, position: ListLayoutEngine.ScrollPosition = .nearest, animated: Bool = true) -> Bool {
        touch()
        let found = engine.scrollToRow(id, position: position, animated: animated)
        startLink()
        return found
    }

    public func setImage(_ image: CGImage?, forKey key: String) {
        surface.setImage(image, forKey: key)
        startLink()
    }

    public func invalidateRows(hostVariant: Int? = nil) {
        if let hostVariant {
            var appearance = engine.appearance
            appearance.hostVariant = hostVariant
            engine.setAppearance(appearance)
        } else {
            engine.invalidateAllRows()
        }
        startLink()
    }

    private func touch() { engine.advance(to: CACurrentMediaTime()) }

    // MARK: Rename

    @discardableResult
    public func beginRename(_ rowID: String, textName: String = "title") -> Bool {
        guard let frame = engine.textFrame(textName, ofRow: rowID) else { return false }
        engine.setRenaming(rowID)
        engine.setHidden(tags: [], names: [textName], forRow: rowID)
        startLink()
        onRename?(rowID, frame)
        return true
    }

    public func endRename() {
        guard let id = engine.renamingID else { return }
        engine.setHidden(tags: [], names: [], forRow: id)
        engine.setRenaming(nil)
        startLink()
    }

    public func textFrame(_ name: String = "title", ofRow id: String) -> CGRect? { engine.textFrame(name, ofRow: id) }

    // MARK: Frame loop

    public func setNeedsRedraw() {
        engine.setNeedsDisplay()
        startLink()
    }

    private func startLink() {
        if link == nil, window != nil {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        let dt = lastTick > 0 ? min(0.05, link.targetTimestamp - lastTick) : refreshInterval
        lastTick = link.targetTimestamp
        onTick?(link)
        let moving = scrollView.isTracking || scrollView.isDecelerating
        surface.inMotion = moving || onTick != nil || surface.stats.isRecording
        if engine.isDragging, engine.autoscroll(frameSeconds: dt) { syncScrollView() }
        if surface.drawIfNeeded(layer: metalView.metalLayer, now: link.targetTimestamp) || moving {
            idleTicks = 0
        } else {
            idleTicks += 1
            if idleTicks > 4, onTick == nil {
                link.isPaused = true
                lastTick = 0
            }
        }
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else {
            updateAppearance()
            setNeedsRedraw()
        }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
        settingOffset = true
        scrollView.frame = bounds
        settingOffset = false
        let scale = metalView.metalLayer.contentsScale
        metalView.metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        engine.setViewport(width: bounds.width, height: Double(bounds.height), scale: scale)
        syncScrollView()
        setNeedsRedraw()
    }

    private func updateAppearance() {
        let traits = traitCollection
        let scale = window?.screen.scale ?? traits.displayScale
        if scale > 0, scale != metalView.metalLayer.contentsScale {
            metalView.metalLayer.contentsScale = scale
            surface.setScale(scale)
            setNeedsLayout()
        }
        var appearance = engine.appearance
        appearance.isDark = traits.userInterfaceStyle == .dark
        appearance.contentSizeCategory = traits.preferredContentSizeCategory.rawValue
        appearance.increasedContrast = traits.accessibilityContrast == .high
        engine.setAppearance(appearance)
        engine.motion.reduced = UIAccessibility.isReduceMotionEnabled
        setNeedsRedraw()
    }

    private func frameDrawn() {
        syncScrollView()
        accessibilityCache = nil
        if let id = engine.renamingID, let frame = engine.textFrame("title", ofRow: id) { renameFrameMoved?(id, frame) }
    }

    /// The scroll view follows the engine: its content size is the list's height; an offset the engine moved on
    /// its own (anchoring, an animated scroll to a row, autoscroll) moves the scroll view, keeping a fling's
    /// momentum by moving it by the same amount.
    private func syncScrollView() {
        // With system insets UIKit adds them around the content: the engine's height includes them.
        let height = CGFloat(max(0, engine.contentHeight - systemTop - systemBottom))
        settingOffset = true
        defer { settingOffset = false }
        if abs(scrollView.contentSize.height - height) > 0.5 || scrollView.contentSize.width != bounds.width {
            scrollView.contentSize = CGSize(width: bounds.width, height: height)
        }
        let target = CGFloat(engine.offset - systemTop)
        if abs(scrollView.contentOffset.y - target) > 0.25 {
            scrollView.contentOffset.y = target
        }
    }

    // MARK: UIScrollViewDelegate

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !settingOffset else { return }
        engine.setOffset(Double(scrollView.contentOffset.y) + systemTop)
        startLink()
    }

    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool { true }

    // MARK: Gestures

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard let row = engine.row(at: point) else { return }
        if let region = engine.region(at: point)?.region.name { onRegion?(row.id, region) } else { onSelect?(row.id) }
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        touch()
        switch gesture.state {
        case .began, .changed: engine.setHovered(engine.row(at: gesture.location(in: self))?.id)
        default: engine.setHovered(nil)
        }
        startLink()
    }

    /// A long press arms a drag; moving past a few points lifts the row (and closes the context menu). A still press
    /// leaves the menu to UIKit.
    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        touch()
        switch gesture.state {
        case .began:
            longPressStart = engine.row(at: point).map { ($0.id, point) }
        case .changed:
            if engine.isDragging {
                engine.moveDrag(to: point)
            } else if dragEnabled, let start = longPressStart,
                      hypot(point.x - start.point.x, point.y - start.point.y) > 8 {
                menuInteraction.dismissMenu()
                if engine.beginDrag(rowID: start.rowID, at: start.point) {
                    scrollView.panGestureRecognizer.isEnabled = false
                    engine.moveDrag(to: point)
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            }
        case .ended:
            if engine.isDragging { engine.endDrag(drop: true) }
            finishLongPress()
        case .cancelled, .failed:
            if engine.isDragging { engine.endDrag(drop: false) }
            finishLongPress()
        default:
            break
        }
        startLink()
    }

    private func finishLongPress() {
        longPressStart = nil
        scrollView.panGestureRecognizer.isEnabled = true
        syncScrollView()
    }

    public func cancelDrag() {
        touch()
        engine.endDrag(drop: false)
        finishLongPress()
        startLink()
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: Context menu

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !engine.isDragging, let row = engine.row(at: convert(location, from: scrollView)),
              let menu = contextMenu?(row.id) else { return nil }
        return UIContextMenuConfiguration(identifier: row.id as NSString, previewProvider: nil) { _ in menu }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configuration: UIContextMenuConfiguration,
                                       highlightPreviewForItemWithIdentifier identifier: any NSCopying)
        -> UITargetedPreview? {
        preview(for: identifier)
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configuration: UIContextMenuConfiguration,
                                       dismissalPreviewForItemWithIdentifier identifier: any NSCopying)
        -> UITargetedPreview? {
        preview(for: identifier)
    }

    /// The row as drawn, in a view at the row's frame: what lifts while the menu shows.
    private func preview(for identifier: any NSCopying) -> UITargetedPreview? {
        guard let id = identifier as? String ?? (identifier as? NSString).map({ $0 as String }),
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }),
              let image = surface.renderRow(id) else { return nil }
        let view = UIImageView(image: UIImage(cgImage: image, scale: surface.scale, orientation: .up))
        view.frame = CGRect(origin: .zero, size: row.frame.size)
        let parameters = UIPreviewParameters()
        let highlight = row.row.flatMap { item in
            engine.presenter.highlight(.selection, for: item, size: row.frame.size, context: engine.context(for: item))
        }
        if let highlight {
            parameters.visiblePath = UIBezierPath(roundedRect: highlight.frame, cornerRadius: highlight.radius)
        }
        parameters.backgroundColor = .systemBackground
        let center = CGPoint(x: row.frame.midX, y: row.frame.midY)
        return UITargetedPreview(view: view, parameters: parameters,
                                 target: UIPreviewTarget(container: self, center: center))
    }

    // MARK: Accessibility

    override public var isAccessibilityElement: Bool {
        get { false }
        set {}
    }

    override public var accessibilityLabel: String? {
        get { accessibilityListLabel }
        set {}
    }

    /// What VoiceOver walks: the drawn rows, and the views a host put over the list, in its scroll view or on the list
    /// (SwiftUI items standing in a row's room, a row's swipe actions, an inline rename field), in list order. A row with no label is only room under such a
    /// view and is left out. Without the views, VoiceOver and UI tests could not reach a hosted item or a swipe action.
    override public var accessibilityElements: [Any]? {
        get {
            let rows = accessibilityRows()
            let overlays = (scrollView.subviews + subviews.filter { $0 !== metalView && $0 !== scrollView })
                .filter(Self.isAccessibilityOverlay)
            guard !overlays.isEmpty else { return rows }
            var placed: [(y: CGFloat, order: Int, element: Any)] = rows.enumerated().map { index, row in
                (row.accessibilityFrameInContainerSpace.minY, index, row)
            }
            for (index, view) in overlays.enumerated() {
                placed.append((view.convert(view.bounds, to: self).minY, rows.count + index, view))
            }
            // At one height a row comes before the view over it (a row, then its swipe actions).
            return placed.sorted { ($0.y, $0.order) < ($1.y, $1.order) }.map(\.element)
        }
        set {}
    }

    /// A view a host added that VoiceOver should reach: shown, not hidden from VoiceOver (the spinners' overlay), and
    /// not one of UIKit's scroll indicators (`_UIScrollViewScrollIndicator`; a SwiftUI host's view is `_UIHostingView`).
    static func isAccessibilityOverlay(_ view: UIView) -> Bool {
        !view.isHidden && view.alpha > 0.01 && !view.accessibilityElementsHidden
            && !NSStringFromClass(type(of: view)).contains("ScrollIndicator")
    }

    private func accessibilityRows() -> [UIAccessibilityElement] {
        do {
            if let accessibilityCache { return accessibilityCache }
            let presenter = engine.presenter
            let elements = engine.drawnRows.compactMap { visible -> UIAccessibilityElement? in
                guard let row = visible.row else { return nil }
                let info = presenter.accessibility(for: row)
                guard !info.label.isEmpty || !(info.identifier ?? "").isEmpty else { return nil }
                let element = ListRowAccessibilityElement(accessibilityContainer: self)
                element.rowID = row.id
                element.host = self
                element.accessibilityLabel = info.label
                element.accessibilityValue = info.isExpandable ? [info.value, info.isExpanded ? "expanded" : "collapsed"]
                    .compactMap { $0 }.joined(separator: ", ") : info.value
                element.accessibilityHint = info.hint
                element.accessibilityIdentifier = info.identifier
                var traits: UIAccessibilityTraits = .button
                if engine.selection.contains(row.id) { traits.insert(.selected) }
                if info.isHeading { traits.insert(.header) }
                element.accessibilityTraits = traits
                element.accessibilityFrameInContainerSpace = visible.frame
                element.accessibilityCustomActions = info.actions.map { name in
                    UIAccessibilityCustomAction(name: name) { [weak self] _ in
                        self?.onAccessibilityAction?(row.id, name)
                        return true
                    }
                }
                return element
            }
            accessibilityCache = elements
            return elements
        }
    }

    override public var accessibilityCustomRotors: [UIAccessibilityCustomRotor]? {
        get {
            var names: [String] = []
            let presenter = engine.presenter
            for item in engine.items {
                for name in presenter.accessibility(for: item.row).rotors where !names.contains(name) { names.append(name) }
            }
            return names.map { name in
                UIAccessibilityCustomRotor(name: name) { [weak self] predicate in
                    self?.rotorResult(name, predicate)
                }
            }
        }
        set {}
    }

    private func rotorResult(_ rotor: String, _ predicate: UIAccessibilityCustomRotorSearchPredicate)
        -> UIAccessibilityCustomRotorItemResult? {
        let items = engine.items
        let presenter = engine.presenter
        let current = (predicate.currentItem.targetElement as? ListRowAccessibilityElement)?.rowID
        let start = current.flatMap { engine.index(of: $0) }
        let forward = predicate.searchDirection == .next
        let indices: [Int]
        if let start {
            indices = forward ? Array((start + 1)..<items.count) : Array((0..<start).reversed())
        } else {
            indices = forward ? Array(0..<items.count) : Array((0..<items.count).reversed())
        }
        for index in indices where presenter.accessibility(for: items[index].row).rotors.contains(rotor) {
            let id = items[index].row.id
            engine.scrollToRow(id, position: .nearest, animated: false)
            _ = engine.frame(at: max(engine.now, CACurrentMediaTime()))
            syncScrollView()
            accessibilityCache = nil
            setNeedsRedraw()
            guard let element = accessibilityRows().compactMap({ $0 as? ListRowAccessibilityElement }).first(where: { $0.rowID == id })
            else { return nil }
            return UIAccessibilityCustomRotorItemResult(targetElement: element, targetRange: nil)
        }
        return nil
    }

    override public func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let page = Double(bounds.height) * 0.8
        switch direction {
        case .up: engine.setOffset(max(engine.scroller.minOffset, engine.offset - page))
        case .down: engine.setOffset(min(engine.scroller.maxOffset, engine.offset + page))
        default: return false
        }
        syncScrollView()
        setNeedsRedraw()
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }
}

/// A visible row for VoiceOver; activating it selects the row.
final class ListRowAccessibilityElement: UIAccessibilityElement {
    var rowID = ""
    weak var host: MetalListView?

    override func accessibilityActivate() -> Bool {
        host?.onSelect?(rowID)
        return true
    }
}

/// An SF Symbol (or asset) as a mask at its own size for a point size, weight and scale.
func iosSymbolImage(_ symbol: ListSymbol, _ scale: CGFloat) -> CGImage? {
    let weight: UIImage.SymbolWeight
    switch symbol.weight {
    case ..<(-0.6): weight = .ultraLight
    case ..<(-0.3): weight = .thin
    case ..<(-0.1): weight = .light
    case ..<0.1: weight = .regular
    case ..<0.27: weight = .medium
    case ..<0.35: weight = .semibold
    case ..<0.5: weight = .bold
    case ..<0.6: weight = .heavy
    default: weight = .black
    }
    let imageScale: UIImage.SymbolScale = symbol.scale == 0 ? .small : symbol.scale == 2 ? .large : .medium
    let configuration = UIImage.SymbolConfiguration(pointSize: symbol.pointSize, weight: weight, scale: imageScale)
    guard let image = UIImage(systemName: symbol.name, withConfiguration: configuration)
        ?? UIImage(named: symbol.name) else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = false
    let rendered = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
        image.withTintColor(.black).draw(in: CGRect(origin: .zero, size: image.size))
    }
    return rendered.cgImage
}
#endif
