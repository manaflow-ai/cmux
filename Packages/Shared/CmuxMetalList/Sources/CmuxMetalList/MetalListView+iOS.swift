// Pattern source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/MetalTranscriptView+iOS.swift
// (feat-cmux-next-metal-transcript): a CAMetalLayer under a transparent UIScrollView, so physics are UIKit's.
#if os(iOS)
import CmuxMetalListCore
import CoreText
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
    /// The menu for a long press on a row (nil: none), built when it opens, from the list as it is then, as the UIKit
    /// list builds its own (`UIContextMenuConfiguration`'s action provider). The preview is the row as drawn.
    public var contextMenu: ((_ rowID: String) -> UIMenu?)?
    /// Whether a long press on row `rowID` offers a menu, asked as the hold begins (nil: every row does while
    /// `contextMenu` is set). Cheap: the menu itself is not built then (`contextMenu`).
    public var menuOffered: ((_ rowID: String) -> Bool)?
    /// A finger held on row `rowID` past the scroll view's touch delay (the menu's interaction asks for the row's menu
    /// then), and nil as the hold lifts the row (the drag's lift, or the menu showing): the host shows its press for
    /// that time, as a collection view highlights the cell under a held finger and lets it go at the lift.
    public var onMenuHold: ((_ rowID: String?) -> Void)?
    /// Live views the host lays over a row's menu preview, in the row's coordinates: the parts it draws outside the list
    /// (a spinner, a shimmer), which the drawn row lacks. A UICollectionView's preview is the live cell, parts included.
    public var previewOverlays: ((_ row: ListVisibleRow) -> [UIView])?
    /// Rename started: overlay a native UITextField at `textFrame` (this view's coordinates), call `endRename()`.
    public var onRename: ((_ rowID: String, _ textFrame: CGRect) -> Void)?
    public var renameFrameMoved: ((_ rowID: String, _ textFrame: CGRect) -> Void)?
    public var onAccessibilityAction: ((_ rowID: String, _ action: String) -> Void)?
    /// Runs on every display-link tick before drawing (a bench drives scrolling and updates from it).
    public var onTick: ((CADisplayLink) -> Void)? { didSet { if onTick != nil { startLink() } } }
    /// Whether a long press then a move lifts a draggable row, through the system's drag (`+SystemDrag`): the context
    /// menu shows for a still press.
    public var dragEnabled = true
    /// A tap the owner plays as the system's drag lifts a row, over the system's own (none by default). The list
    /// played a selection tick here, which the UICollectionView list's lift has no counterpart for: every lift
    /// gave a second tap in the hand.
    public var liftFeedback: (() -> Void)?
    /// What VoiceOver calls the list.
    public var accessibilityListLabel = "List"
    /// Draws each scroll step's frame in the step's own turn, presented with its commit (`drawWithCommit`), rather
    /// than at the display link's tick: the rows and the views the owner places over them from `onFrame` (the phone's
    /// hosted spinners and live text) reach the screen in one update. The tick ran before or after UIKit's scroll step
    /// in a refresh, so a fling showed those views a frame's scroll from their rows (the n5000 fling at 999fcb25: 27 of
    /// 906 frames with a view beside no row, old 2 of 888). The owner also sets `surface.presentsWithTransaction` for
    /// the frames its ticks draw.
    public var drawsOnScroll = false

    private let metalView = ListMetalLayerView()
    private var link: CADisplayLink?
    private var idleTicks = 0
    private var lastTick: CFTimeInterval = 0
    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    /// Set while this view moves the scroll view itself, so the delegate does not read it as the person's scroll.
    private var settingOffset = false
    private var accessibilityCache: [ListRowAccessibilityElement]?
    private var accessibilityElementsByID: [String: ListRowAccessibilityElement] = [:]
    /// A `drawWithCommit` asked for before the list had a window or a size: the next layout draws it, in the commit
    /// that first shows the list.
    public private(set) var drawsWithLayout = false
    lazy var menuInteraction = UIContextMenuInteraction(delegate: self)
    /// The row whose menu the interaction asked for in this touch, until the touch or its menu ends (`+HeldRowGone`).
    var menuAskedRow: String?
    /// A held row left the list and its menu or lifted preview was ended (`+HeldRowGone`; tests and probes).
    public var menuOfGoneRowEnded: ((_ rowID: String) -> Void)?
    /// The row a system drag is lifting, and where the press was (`+SystemDrag`).
    var systemDragStart: (rowID: String, point: CGPoint)?
    /// Menu previews the system shows now, per row, and the preview views made (`+MenuPreview`).
    var menuPreviewsShown: [String: Int] = [:]
    let menuPreviewViews = NSHashTable<ListMenuPreviewView>.weakObjects()
    /// Rows whose menu shows, from its start to the end of its dismissal (`+MenuPreview`).
    var menusShown: Set<String> = []
    /// Whether a menu opened in the finger's touch now (`+MenuTap`): its release opens no row.
    var menuOpenedInTouch = false
    /// The menu interaction's own gesture recognizers, and those of them that began in this touch (`+MenuTap`).
    public internal(set) var menuRecognizers: [UIGestureRecognizer] = []
    var menuRecognizersBegan: Set<ObjectIdentifier> = []
    /// From a drop until its preview starts to fly the list draws nothing new (`+DropHold`).
    public internal(set) var holdsFrameForDrop = false
    /// The held row's pressed image over it until the next frame drawn, which shows the press (`+PressImage`).
    public internal(set) var pressImageLayer: CALayer?
    /// The row whose pressed image stands in: let go before a frame showed the press, it comes down at the tick.
    var pressImageRowID: String?
    /// The dropped row the system's drop preview flies to, clear until it lands (`+SystemDrag`).
    var droppingRow: String?
    /// The last row drawn alone as an image, and the display it was drawn from (`rowImage`, `+MenuPreview`).
    var rowImageCache: (id: String, images: [ListLayoutKey: CGImage])?
    /// Images of the cached row being drawn without a wait (`+HoldImages`), and whether a pass that could not start
    /// waits for a GPU slot.
    var rowImagesDrawing: Set<ListLayoutKey> = []
    var rowImagesAwaitSlot = false
    /// Draws row images without waiting for the GPU (nil: `ListSurface.renderRowsLater`): `done` on the main thread,
    /// false when the pass could not start. Tests put their own here to hold the images back.
    public var rowImageDrawer: ((_ id: String, _ displays: [ListRowDisplay],
                                 _ done: @escaping ([CGImage]?) -> Void) -> Bool)?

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
        // The emoji and CJK fonts a row's name may fall back to, opened off the main thread now rather than at the
        // first frame that draws one (`ListFontWarmer`).
        ListFontWarmer.shared.warmFallbacks(for: UIFont.preferredFont(forTextStyle: .body) as CTFont)
        surface.configure(metalView.metalLayer)
        surface.onFrame = { [weak self] _ in self?.frameDrawn() }
        surface.onFrameDue = { [weak self] in self?.startLink() }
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
        let before = scrollView.gestureRecognizers ?? []
        scrollView.addInteraction(menuInteraction)
        let added = (scrollView.gestureRecognizers ?? []).filter { added in !before.contains { $0 === added } }
        watchMenuRecognizers(added)
        installSystemDrag()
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
        endMenuOfGoneRow()
    }

    /// The rows that came, went or changed (`ListLayoutEngine.apply(_ edit:animated:options:)`), shown as a snapshot
    /// with them would be: false when the edit does not fit the rows shown, and then nothing changed (apply a snapshot).
    @discardableResult
    public func apply(_ edit: ListEdit, animated: Bool) -> Bool {
        touch()
        guard engine.apply(edit, animated: animated) else { return false }
        syncScrollView()
        startLink()
        endMenuOfGoneRow()
        return true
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

    func touch() { engine.advance(to: CACurrentMediaTime()) }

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

    func startLink() {
        if link == nil, window != nil {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    /// Draws the frame due now and presents it with this turn's commit, not at the next display-link tick: the rows
    /// reach the screen in the same update as the views this turn laid out, as a UICollectionView's cells do. The
    /// phone's Workspaces list calls it for its first rows and for the search drawer's tuck, which a tick drew one or
    /// two refreshes after the drawer (its open clip at 999fcb25: two frames of the drawer over no rows, where the
    /// UICollectionView list showed one, over its rows). The engine first takes the scroll view's offset and insets,
    /// which UIKit may not have told it of yet in this turn. Returns whether it drew (not yet when off screen: its first
    /// layout draws). `waitsForDrawable` false: with every drawable in use the frame waits for the next tick instead.
    @discardableResult
    public func drawWithCommit(waitsForDrawable: Bool = true) -> Bool {
        guard !surface.rendersOffMain, !holdsFrameForDrop else { return false }
        guard window != nil, bounds.width > 0, bounds.height > 0, engine.viewportHeight > 0 else {
            // A list given its rows before it is on screen (a SwiftUI host updates its view before the view joins the
            // window): its first layout draws them, so they show in the commit that shows the list. The open clip at
            // 08fbbd85 showed the new screen's drawer over no rows for three refreshes, until the display link drew.
            drawsWithLayout = true
            setNeedsLayout()
            return false
        }
        drawsWithLayout = false
        if usesSystemInsets, abs(engine.contentInsetTop - (systemTop + extraTopInset)) > 0.25 { systemInsetsChanged() }
        let offset = Double(scrollView.contentOffset.y) + systemTop
        if !settingOffset, abs(engine.offset - offset) > 0.25 { engine.setOffset(offset) }
        let inTransaction = surface.presentsWithTransaction
        surface.presentsWithTransaction = true
        defer { surface.presentsWithTransaction = inTransaction }
        startLink()
        return surface.drawIfNeeded(layer: metalView.metalLayer, now: max(engine.now, CACurrentMediaTime()),
                                    waitsForDrawable: waitsForDrawable)
    }

    /// How far in time one autoscroll step goes: the time since the last tick, at most one refresh. A late tick (the
    /// main thread held) scrolls one frame's worth, not the whole wait's: the parity run at d6ef20ba lost 158 ms of
    /// frames as the autoscroll began and the next frame jumped 98 pt, which took the list 164 pt in a hold where the
    /// UIKit list scrolled 74.
    public static func autoscrollSeconds(dt: Double, refreshInterval: Double) -> Double {
        refreshInterval > 0 ? min(dt, refreshInterval) : dt
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        let dt = lastTick > 0 ? min(0.05, link.targetTimestamp - lastTick) : refreshInterval
        lastTick = link.targetTimestamp
        onTick?(link)
        if pressImageLayer != nil, engine.pressedID != pressImageRowID { pressImageMayGo() }
        let moving = scrollView.isTracking || scrollView.isDecelerating
        surface.inMotion = moving || onTick != nil || surface.stats.isRecording
        let step = Self.autoscrollSeconds(dt: dt, refreshInterval: refreshInterval)
        let scrolled = engine.isDragging && engine.autoscroll(frameSeconds: step)
        if scrolled { syncScrollView() }
        if scrolled != ListTimelineProbe.autoscrolling {
            ListTimelineProbe.autoscrolling = scrolled
            ListTimelineProbe.log?("AUTOSCROLL-\(scrolled ? "START" : "STOP") list=metal t=\(CACurrentMediaTime())")
        }
        if holdsFrameForDrop {
            idleTicks = 0
            return
        }
        let serialBefore = surface.frameSerial, deferredBefore = surface.framesDeferred
        let drew = surface.drawIfNeeded(layer: metalView.metalLayer, now: link.targetTimestamp)
        if engine.isDragging, let log = ListTimelineProbe.log {
            log("MTICK t=\(link.timestamp) now=\(CACurrentMediaTime()) dt=\(String(format: "%.4f", dt)) "
                + "scrolled=\(scrolled) off=\(String(format: "%.1f", engine.offset)) "
                + "sv=\(String(format: "%.1f", scrollView.contentOffset.y)) "
                + "drawn=\(String(format: "%.1f", engine.lastFrame.offset)) serial=\(surface.frameSerial) "
                + "made=\(surface.frameSerial > serialBefore) deferred=\(surface.framesDeferred > deferredBefore) "
                + "lost=\(surface.framesLost) due=\(drew)")
        }
        if drew || moving {
            idleTicks = 0
        } else {
            idleTicks += 1
            if idleTicks > 4, onTick == nil, pressImageLayer == nil {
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
            if drawsWithLayout { setNeedsLayout() }
        }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
        // The engine takes its size before the scroll view moves: the scroll view's frame change calls back into the
        // host (a scroll), which can draw, and a draw before the size was a frame of no rows (the first layout's
        // frame at 5965d27a: viewport 0 by 0, nothing drawn, and the layout's own draw skipped as done).
        let scale = metalView.metalLayer.contentsScale
        metalView.metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        engine.setViewport(width: bounds.width, height: Double(bounds.height), scale: scale)
        settingOffset = true
        scrollView.frame = bounds
        settingOffset = false
        syncScrollView()
        setNeedsRedraw()
        if drawsWithLayout, window != nil, bounds.width > 0, bounds.height > 0 { drawWithCommit() }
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
        pressImageMayGo()
        syncScrollView()
        accessibilityCache = nil
        refreshMenuPreviews()
        if let id = engine.renamingID, let frame = engine.textFrame("title", ofRow: id) { renameFrameMoved?(id, frame) }
    }

    /// The scroll view follows the engine: its content size is the list's height; an offset the engine moved on
    /// its own (anchoring, an animated scroll to a row, autoscroll) moves the scroll view, keeping a fling's
    /// momentum by moving it by the same amount.
    func syncScrollView() {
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
        if drawsOnScroll { drawWithCommit() }
    }

    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool { true }

    // MARK: Gestures

    @objc private func tapped(_ gesture: UITapGestureRecognizer) { tapEnded(at: gesture.location(in: self)) }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        touch()
        switch gesture.state {
        case .began, .changed: engine.setHovered(engine.row(at: gesture.location(in: self))?.id)
        default: engine.setHovered(nil)
        }
        startLink()
    }

    public func cancelDrag() {
        touch()
        engine.endDrag(drop: false)
        systemDragStart = nil
        syncScrollView()
        startLink()
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                  shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: Context menu

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !engine.isDragging, let row = engine.row(at: convert(location, from: scrollView)) else { return nil }
        let id = row.id
        // The hold's press, then the row's images; the menu is built when it opens (never, for a drag). Built here, it
        // held the main thread 20 to 158 ms as the hold began and the press drew after it: 200 to 358 ms after the
        // touch, where the UIKit row's showed at 160 to 183 ms (the parity runs at 87b4d8a9 and db0d55c8).
        onMenuHold?(id)
        guard contextMenu != nil, menuOffered?(id) ?? true else { return nil }
        menuAskedRow = id
        if onMenuHold != nil {
            drawHoldPress()
            startHoldImages(id)
        }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            self?.menuOpens(id)
        }
    }

    /// The held row's preview, while the finger is down: never waits for the GPU (`holdPreviewImage`). Until its image
    /// is drawn it shows the row as the screen has it (`liveRowView`), the list drawing the row under it.
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configuration: UIContextMenuConfiguration,
                                       highlightPreviewForItemWithIdentifier identifier: any NSCopying)
        -> UITargetedPreview? {
        preview(for: identifier, waits: false)
    }

    /// The menu has gone: no finger holds the row, and its image is drawn here when the hold's has not come.
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configuration: UIContextMenuConfiguration,
                                       dismissalPreviewForItemWithIdentifier identifier: any NSCopying)
        -> UITargetedPreview? {
        preview(for: identifier, waits: true)
    }

    /// The row as drawn, in a view at the row's frame: what lifts while the menu shows. `waits`: an image not yet drawn
    /// is drawn now; else the view waits for it, clear (`+HoldImages`).
    private func preview(for identifier: any NSCopying, waits: Bool) -> UITargetedPreview? {
        guard let id = identifier as? String ?? (identifier as? NSString).map({ $0 as String }),
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }),
              let display = previewDisplay(id) else { return nil }
        let image = waits ? rowImage(id, display: display) : holdPreviewImage(id, display: display)
        guard waits ? image != nil : true else { return nil }
        let view = ListMenuPreviewView(image: nil)
        view.frame = CGRect(origin: .zero, size: row.frame.size)
        view.rowID = id
        view.display = display
        view.onShown = { [weak self] shown in self?.menuPreview(of: id, shown: shown) }
        menuPreviewViews.add(view)
        // The fill is the preview's own, and the system's platter is clear: the system takes the preview view away
        // a commit before its platter, and an opaque platter stood over the row for one refresh as the dismissal
        // ended (the pin clip at 68255119 and in the probe run 20261226T015133Z-57445: the slot empty for 23 ms after
        // the list had drawn the row).
        if let image {
            fill(view, image: image, row: row)
        } else if let standIn = liveRowView(row) {
            // Until the drawn image lands, the row as the screen shows it: the system's lift and scale move the row,
            // never an empty view.
            view.addSubview(standIn)
            view.standIn = standIn
            view.backgroundColor = .systemBackground
        } else {
            view.backgroundColor = .clear
        }
        surface.onTimed?(image != nil ? "preview drawn" : "preview waits", CACurrentMediaTime(), 0)
        let parameters = UIPreviewParameters()
        let highlight = row.row.flatMap { item in
            engine.presenter.highlight(.selection, for: item, size: row.frame.size, context: engine.context(for: item))
        }
        if let highlight {
            parameters.visiblePath = UIBezierPath(roundedRect: highlight.frame, cornerRadius: highlight.radius)
        }
        parameters.backgroundColor = .clear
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

    /// What VoiceOver walks: every row of the list, as a collection view's cells are all reachable, and the views a
    /// host put over the list, in its scroll view or on the list (SwiftUI items standing in a row's room, a row's
    /// swipe actions), in list order. A row with no label is only room under such a view and is no element. Without
    /// the views, VoiceOver and UI tests could not reach a hosted item or a swipe action.
    override public var accessibilityElements: [Any]? {
        get {
            let rows = accessibilityRows()
            let overlays = (scrollView.subviews + subviews.filter { $0 !== metalView && $0 !== scrollView })
                .filter(Self.isAccessibilityOverlay)
            guard !overlays.isEmpty else { return rows }
            // Each view goes before the first row whose slot starts below it (at one height a row comes before the
            // view over it: a row, then its swipe actions). Rows are in list order: a binary search each.
            var placed: [Any] = []
            placed.reserveCapacity(rows.count + overlays.count)
            let tops = rows.map { engine.slotFrame($0.index)?.minY ?? 0 }
            var next = 0
            for (y, view) in overlays.map({ ($0.convert($0.bounds, to: self).minY, $0) }).sorted(by: { $0.0 < $1.0 }) {
                var low = next, high = rows.count
                while low < high {
                    let mid = (low + high) / 2
                    if tops[mid] <= y { low = mid + 1 } else { high = mid }
                }
                placed.append(contentsOf: rows[next..<low].map { $0 as Any })
                placed.append(view)
                next = low
            }
            placed.append(contentsOf: rows[next...].map { $0 as Any })
            return placed
        }
        set {}
    }

    /// A view a host added that VoiceOver should reach: shown, not hidden from VoiceOver (the spinners' overlay), and
    /// not one of UIKit's scroll indicators (`_UIScrollViewScrollIndicator`; a SwiftUI host's view is `_UIHostingView`).
    static func isAccessibilityOverlay(_ view: UIView) -> Bool {
        !view.isHidden && view.alpha > 0.01 && !view.accessibilityElementsHidden
            && !NSStringFromClass(type(of: view)).contains("ScrollIndicator")
    }

    /// One element per row of the list, kept by row id (VoiceOver's focus stays on its element as rows change); each
    /// reads its row's words, place and state when VoiceOver asks (`ListRowAccessibilityElement`).
    func accessibilityRows() -> [ListRowAccessibilityElement] {
        if let accessibilityCache { return accessibilityCache }
        var kept: [String: ListRowAccessibilityElement] = [:]
        kept.reserveCapacity(engine.items.count)
        let elements = engine.items.enumerated().map { index, item -> ListRowAccessibilityElement in
            let id = item.row.id
            let element = accessibilityElementsByID[id] ?? ListRowAccessibilityElement(accessibilityContainer: self)
            element.rowID = id
            element.index = index
            element.host = self
            kept[id] = element
            return element
        }
        accessibilityElementsByID = kept
        accessibilityCache = elements
        return elements
    }

    /// A row's VoiceOver element: a host moves VoiceOver to it (`UIAccessibility.post(notification: .layoutChanged,
    /// argument:)`), as onto a collection view's cell.
    public func accessibilityElement(forRow id: String) -> Any? {
        accessibilityRows().first { $0.rowID == id }
    }

    /// The row's words and state for VoiceOver (`ListRowAccessibilityElement`).
    func accessibilityInfo(_ id: String) -> ListRowAccessibility? {
        engine.item(id).map { engine.presenter.accessibility(for: $0.row) }
    }

    /// VoiceOver moved to a row off screen: the list scrolls it into view, as a collection view does.
    func accessibilityFocused(_ id: String) {
        guard let index = engine.index(of: id), let slot = engine.slotFrame(index) else { return }
        let clearTop = engine.contentInsetTop, clearBottom = Double(bounds.height) - engine.contentInsetBottom
        guard slot.minY < clearTop || slot.maxY > clearBottom else { return }
        engine.scrollToRow(id, position: .nearest, animated: false)
        _ = engine.frame(at: max(engine.now, CACurrentMediaTime()))
        syncScrollView()
        setNeedsRedraw()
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
            guard let element = accessibilityRows().first(where: { $0.rowID == id }) else { return nil }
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

/// A row for VoiceOver, drawn or not: its words, traits and actions are the presenter's for the row as it is now, its
/// frame the row's slot; activating it selects the row.
final class ListRowAccessibilityElement: UIAccessibilityElement {
    var rowID = ""
    var index = 0
    weak var host: MetalListView?

    private var info: ListRowAccessibility? { host?.accessibilityInfo(rowID) }

    override var isAccessibilityElement: Bool {
        get { info.map { !$0.label.isEmpty || !($0.identifier ?? "").isEmpty } ?? false }
        set {}
    }

    override var accessibilityLabel: String? {
        get { info?.label }
        set {}
    }

    override var accessibilityValue: String? {
        get {
            guard let info else { return nil }
            return info.isExpandable ? [info.value, info.isExpanded ? "expanded" : "collapsed"].compactMap { $0 }
                .joined(separator: ", ") : info.value
        }
        set {}
    }

    override var accessibilityHint: String? {
        get { info?.hint }
        set {}
    }

    override var accessibilityIdentifier: String? {
        get { info?.identifier }
        set {}
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            guard let info else { return [] }
            var traits: UIAccessibilityTraits = info.isButton ? .button : []
            if host?.engine.selection.contains(rowID) == true { traits.insert(.selected) }
            if info.isHeading { traits.insert(.header) }
            return traits
        }
        set {}
    }

    override var accessibilityFrameInContainerSpace: CGRect {
        get {
            guard let host, let index = host.engine.index(of: rowID), let slot = host.engine.slotFrame(index) else { return .zero }
            guard let info, info.frameInsetTop > 0 || info.frameInsetTrailing > 0 else { return slot }
            let top = CGFloat(info.frameInsetTop), trailing = CGFloat(info.frameInsetTrailing)
            return CGRect(x: slot.minX, y: slot.minY + top, width: max(0, slot.width - trailing),
                          height: max(0, slot.height - top))
        }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get {
            guard let host else { return .zero }
            return UIAccessibility.convertToScreenCoordinates(accessibilityFrameInContainerSpace, in: host)
        }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let id = rowID
            return info?.actions.map { name in
                UIAccessibilityCustomAction(name: name) { [weak host] _ in
                    host?.onAccessibilityAction?(id, name)
                    return true
                }
            }
        }
        set {}
    }

    override func accessibilityElementDidBecomeFocused() {
        host?.accessibilityFocused(rowID)
    }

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
