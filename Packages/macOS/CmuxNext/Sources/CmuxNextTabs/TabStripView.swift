public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import Observation
import QuartzCore

/// The tab strip for one pane.
///
/// Reads a `TabStripModel`, lays tabs out with `TabLayoutEngine`, and animates
/// between layouts with per-tab springs on a display link, so open, close,
/// reorder, and scroll all retarget smoothly mid-flight. All user actions go
/// out as `TabStripIntent`s through `model.send`; the strip never edits the
/// model itself.
public final class TabStripView: NSView {
    public enum Background: Sendable {
        case none
        /// One Liquid Glass panel behind all tabs.
        case glass
    }

    /// Height the strip is designed for (density token).
    public static var preferredHeight: CGFloat { Metrics.tabStripHeight }

    public let model: TabStripModel

    public weak var previewProvider: (any TabPreviewProvider)? {
        didSet { hoverCard.previewProvider = previewProvider }
    }

    /// Fixed metrics instead of the live design tokens. Nil (the default)
    /// follows `DesignSettings.shared`: density and per-metric overrides
    /// apply live, with a relayout and re-measured titles.
    public var customMetrics: TabStripMetrics? {
        didSet { applyTokens(animated: false) }
    }

    /// Metrics in effect. Re-read from the tokens on every settings change.
    public private(set) var metrics: TabStripMetrics = .standard

    /// Empty strip space in the window's top row acts as a titlebar (`actsAsTitlebar`).
    public var dragsWindowFromEmptySpace = true
    /// The pane touches the window's trailing edge (`PaneContentChrome.setPaneTouchesWindowTrailingEdge`): only then does
    /// a top-row strip keep the window its drag room past + (`titlebarTrailingRoom`). True until the layout says.
    public var touchesWindowTrailingEdge = true { didSet { if touchesWindowTrailingEdge != oldValue { needsLayout = true; superview?.needsLayout = true } } }
    /// The + button's tooltip ("New Tab"); nil: none.
    public var newTabToolTip: String? {
        get { newTabButton.themedToolTip }
        set { newTabButton.themedToolTip = newValue }
    }
    /// The + action's shortcut as the person sees it ("⌘T"), read when the pointer comes onto the +.
    public var newTabShortcut: (() -> String?)? {
        get { newTabButton.shortcut }
        set { newTabButton.shortcut = newValue }
    }
    /// A strip exposes its menu on a normal press, with a visible chevron on +.
    public var opensNewTabMenuOnPress = false {
        didSet {
            newTabButton.showsChevron = opensNewTabMenuOnPress
            applyTokens(animated: false)
        }
    }
    /// A separate pane-type chooser beside +; the plus keeps its default-tab action.
    public var showsNewTabMenuButton = false {
        didSet {
            syncNewTabControlsVisibility()
            applyTokens(animated: false)
        }
    }
    /// The trailing controls' look (`TabTunables.trailingButtons`), applied with the design tokens.
    public internal(set) var trailingButtons = TabTunables.effectiveTrailingButtons
    /// The Debug looks the cells last drew (`CellLooks`), for change detection.
    var cellLooks = CellLooks()
    /// The pane-type ⌄ shows: the pane asks for it and the trailing look keeps it.
    var showsTypeChooser: Bool { showsNewTabMenuButton && trailingButtons.showsTypeChooser }
    /// The room between the last tab and the + (Lucas 2026-11-11: the split +'s fill touched the last
    /// tab; then 2 px less, so 2 pt at Default).
    /// The + button's offset after the last tab's slot: the last pill to the button is `Metrics.tabStripEndGap`, the
    /// strip's leading gap, at every density; the slot's trailing inset and the button's own leading inset (a
    /// `tabBackgroundInset` each) count toward it, so this can be negative where a density spaces its tabs wider.
    var newTabLeadingGap: CGFloat { metrics.endGap(scale: window?.backingScaleFactor ?? 2) - 2 * metrics.tabBackgroundInset }
    /// The ⌄ shows only on hover (`tabs.chevronOnHover`, the default) and then inside the +'s own box, so the strip
    /// keeps no room for a hidden ⌄ (Leo 2026-12-14: "there's this gap? i know the gap is for the chevron and stuff,
    /// but like... i feel like it's really awkward at narrower widths").
    var chooserInsidePlus: Bool { showsTypeChooser && TabTunables.chevronOnHover.value }
    /// The ⌄'s part of the + box while it shows inside it (``chooserInsidePlus``): the box's trailing part.
    var insideChooserWidth: CGFloat { (metrics.newTabButtonWidth * 0.45).rounded() }
    /// The ⌄'s frame beside (or, ``chooserInsidePlus``, inside) the + at `buttonFrame`.
    func newTabMenuFrame(beside buttonFrame: CGRect) -> CGRect {
        guard chooserInsidePlus else {
            return CGRect(x: buttonFrame.maxX, y: buttonFrame.minY, width: newTabControlsWidth - buttonFrame.width, height: buttonFrame.height)
        }
        let width = insideChooserWidth
        return CGRect(x: buttonFrame.maxX - width, y: buttonFrame.minY, width: width, height: buttonFrame.height)
    }
    var newTabControlsWidth: CGFloat {
        guard showsTypeChooser, !chooserInsidePlus else { return metrics.newTabButtonWidth }
        // Circles: the ⌄ takes the +'s square, so both circles are one diameter. Split: classic's narrower segment.
        switch trailingButtons {
        case .circles: return metrics.newTabButtonWidth * 2
        case .split: return metrics.newTabButtonWidth + TabTrailingButtons.splitChevronWidth(plusWidth: metrics.newTabButtonWidth)
        case .plates, .glyphs, .merged: return metrics.newTabButtonWidth + Metrics.smallIconSize + Metrics.space2
        }
    }
    var windowControlsInset: CGFloat = 0
    var appliedEdgeLineCover: PaneEdgeLineCover.Insets = .zero
    /// ``naturalWidth`` as the last layout told the strip's superview (``noteNaturalWidth()``).
    var reportedNaturalWidth: CGFloat = -1
    /// The tabs' top the last layout applied (``computeTabTop()``); a move in the window that changes it lays out again.
    var appliedTabTop: CGFloat?
    /// Called after the strip's pane moved in the window (``updateWindowControlsAvoidance()``): the pane's toolbar
    /// re-checks its own place on the top row's line.
    public var onMovedInWindow: (() -> Void)?
    /// The flush corner: the selected tab is the first, on the leading edge (`TabStripView+CornerFlush`).
    var leadsWithSelection = false
    /// The flush corner's state reached the window root since it was turned on.
    var reportedCornerFlush = false
    /// A pane's tab row, the one the flush corner runs into the card; false for the workspace's screen
    /// bar, which is no pane's top row: it neither reports to the flush chrome nor grows a foot.
    public let isPaneTabRow: Bool
    /// The frame in the window the flush chrome last read, so a move (a canvas pan, a widened window)
    /// reports again with the strip's fresh place.
    var reportedCornerFrame: CGRect?
    /// The selected folder tab's bounds (in the strip) the flush chrome last read, so a selection or a
    /// reflow that moves the folder reports again and the shade's hole under it follows.
    var reportedFolderFrame: CGRect?
    /// On the card's top row (``setRunsIntoCard(_:)``): its selected tab may run into the card; true until the chrome says not.
    var runsIntoCard = true
    /// Inside the card while the top row's tabs are folders (``setTonedInCard(_:)``): tones its row, its selected tab a folder.
    var tonedInCard = false
    /// The toned strip's shade and tab-row divider, made on first use (`TabStripView+CornerFlush`).
    var inCardTone: (shade: CAShapeLayer, divider: CAShapeLayer)?
    /// What ``inCardTone`` was last drawn from: a chrome redraw that changes none of it redraws nothing.
    var inCardToneDrawn: InCardToneKey?
    /// The gooey tabs' selection blob (`appearance.gooeyTabs`), made when on; nil under off.
    var goo: TabStripGoo?
    /// The pane's content starts with a toolbar row right under this strip (a browser's omnibar; the pane sets it):
    /// the tab row's divider leaves this pane out, the window's (`CornerFlushChrome`) and this strip's own in-card one,
    /// so the tabs and the omnibar read as one surface (Lawrence, 2026-11-13). A change reports to the window root.
    public var meetsToolbar = false {
        didSet {
            guard meetsToolbar != oldValue else { return }
            reportedCornerFlush = false // the next report reaches the chrome, which redraws the divider
            reportCornerLead()
        }
    }
    /// Active website chrome color (0xAARRGGBB) from the visible browser tab, or nil for non-website tabs.
    /// Connected Tab Sheet matches the active folder tab and its fillets to this color.
    public var activeTabSiteChromeARGB: UInt32? {
        didSet {
            guard oldValue != activeTabSiteChromeARGB else { return }
            applyActiveSiteChrome()
            if CornerFlush.current.isOn { CornerFlushChrome.stripDidChange(self) }
        }
    }

    private func applyActiveSiteChrome() {
        for (id, cell) in cells {
            let next = id == model.selectedID ? activeTabSiteChromeARGB : nil
            if cell.siteChromeARGB != next { cell.siteChromeARGB = next }
        }
    }

    /// Builds right-click menus from the App's action registry. With no
    /// provider (or a nil menu for a chip), right-clicking a chip opens the
    /// group editor bubble.
    public var contextMenuProvider: TabContextMenuProvider?
    /// Native menu tracking; injectable for interaction tests without a nested event loop.
    var presentNewTabMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Inline rename (`TabInlineRename`).
    private(set) lazy var inlineRename = TabInlineRename(strip: self)
    // MARK: Views

    var glassView: GlassPanelView?
    let contentView = FlippedView()
    let tabsClip = FlippedView()
    /// Holds the unpinned tabs, group chips and bands in `tabsClip`'s coordinates (its bounds origin is its
    /// frame origin) and clips them to after the fixed pinned band, so a tab scrolled under the pinned tabs
    /// never draws over them (`TabScrollMapping`, cx-kp9b4). Pinned tabs sit in `tabsClip` itself.
    let scrollingLayer = CALayer()
    /// The line that ends the pinned group (Lawrence msg 20243): `TabStripView+PinnedDivider.swift`.
    let pinnedDivider = TabStripView.makePinnedDivider()
    private(set) lazy var edgeFade = TabEdgeFade(strip: self)
    let newTabButton = NewTabButtonView()
    let newTabMenuButton = PaneTypeMenuButton()
    let hoverCard = TabHoverCardController()
    let groupEditor = TabGroupEditorController()
    var trackingArea: NSTrackingArea?

    // MARK: Layout and animation state

    /// Layer-drawn tabs. One CALayer tree per tab, no NSView per tab.
    var cells: [TabID: TabCell] = [:]
    let windowMain = WindowMainObserver()
    let windowVisibility = WindowVisibilityObserver()
    /// In a window and not hidden (`syncShown`).
    private(set) var isShownInWindow = false
    /// When the strip does not follow its model at once (out of sight, a pane that leaves), and the sync it owes then.
    let syncHold = TabStripSyncHold()
    /// An appearance or scale change came while hidden; applied when shown.
    private var appearanceIsStale = false
    /// Group chips, bands, drag, and optimistic membership.
    var groups = TabStripGroupState()
    /// Every tab's and chip's target geometry (`TabPlace`); Core Animation shows the motion to it.
    var placed: [TabID: TabPlace] = [:]
    var dying: Set<TabID> = []
    /// A closing tab's left neighbour when it closed (nil entry: it was the first tab); `pinClosingTabs`
    /// pins the closing tab to that tab's slot, so a tab opened meanwhile cannot move it a slot.
    var closingAnchors: [TabID: TabID?] = [:]
    /// Tabs in visual order, excluding dying and torn-out tabs.
    var displayed: [TabItem] = []
    var result = TabLayoutResult(slots: [], contentWidth: 0, standardWidth: 0, availableWidth: 0) {
        didSet { slotIndexCache = nil }
    }
    /// The tabs fill the bar: they are narrower than their widest, or scroll (``updateCrowded()``).
    /// The trailing controls then show at rest (`tabs.crowdedControls`), since their kept room is
    /// room the tabs could use.
    public internal(set) var isCrowded = false
    /// ``isCrowded`` changed; the pane's trailing controls (``PaneToolbarView/strip``) follow it.
    public var onCrowdedChange: ((Bool) -> Void)?
    /// ``TabStripModel/holdsOneTab`` at the last sync: its change lays the pane out again (`syncFromModel`).
    var laidOutOneTab: Bool?
    /// `result` indexed by tab (`slotIndex`), built on first use after each layout.
    var slotIndexCache: TabSlotIndex?
    /// The strip moves whose Core Animation transaction has not completed (`applyFrames`, `moveEnded`); the clock that begins them at their commit.
    var movesInFlight: Set<Int> = [], moveClock = TabMoveClock()
    /// Work waiting for every strip move to end (``whenStill(_:)``).
    var stillWaiters: [@MainActor () -> Void] = []
    /// Passes over every cell, by kind (`occlusion`, `separators`, `frames`): what a change cost, for
    /// the switch work budget (a tab switch at rest runs none, at any tab count).
    var rowPasses = TabStripRowPasses()
    /// The strip's scroll offset (its target; a reveal's spring is a Core Animation move).
    var scrollOffset: CGFloat = 0
    /// The last strip move's generation (`TabStripMove`).
    var moveGeneration = 0
    /// When a closing tab's or chip's last move ends: it goes then (`moveEnded`).
    var goesAt: [TabID: CFTimeInterval] = [:]
    /// Takes the scroll part of every move (a reveal's spring, a relayout that keeps the selected tab
    /// in view) and nothing else: what they add now is its presentation x minus its model x (`settleScroll`).
    let scrollProbe: CALayer = {
        let probe = CALayer()
        probe.actions = ["position": NSNull(), "bounds": NSNull()]
        probe.opacity = 0
        return probe
    }()
    /// Tabs whose occlusion mask follows the moves in flight, and when that path ends (`updateOcclusion`).
    var occlusionEnds: [TabID: CFTimeInterval] = [:]
    var closingModeWidth: CGFloat?
    var closingHit = TabClosingModeHit()
    /// Closing mode's exit: the pointer leaving the strip's extended area (`TabClosingModeWatch`).
    private(set) lazy var closingWatch = TabClosingModeWatch(strip: self)
    var hasSynced = false
    var lastSelectedID: TabID?
    var lastModelOrder: [TabID] = []
    /// The model input of the last sync (`syncFromModel` skips its echo).
    var lastSyncedInput: ModelSnapshot?
    var lastStyle: TabStripStyle?
    var lastViewportWidth: CGFloat = -1
    /// What the cells' frames were last written from (`applyFrames`, `followWidth`): a width change that keeps it and
    /// every slot writes no cell (SMOOTH-STRIP). Nil: a cell may sit elsewhere (an opening tab's start, `place`).
    var framedCells: FramedCells?
    /// Drag autoscroll steps on the window's one `MotionClock`; nothing else in the strip does.
    weak var motionClock: MotionClock?
    var observationTask: Task<Void, Never>?
    var tokenObservationTask: Task<Void, Never>?
    private(set) lazy var frameFixture = TabFrameFixture(strip: self) // the film's tab outline (motion.frameOwner.tabOutline)

    // MARK: Pointer state

    var hoveredID: TabID?
    /// The hovered tab changed (nil: the pointer left every tab); the App wakes a hidden page ahead of the click.
    public var onHoverTab: ((TabID?) -> Void)?
    var closeHoveredID: TabID?
    var pressedCloseID: TabID?
    /// A press on a tab's speaker (`TabCell.audioButtonRect`): its release there mutes or unmutes the tab.
    var pressedAudioID: TabID?
    /// The tab whose speaker the pointer is on: its fill and the strip's tooltip.
    var audioHoveredID: TabID?
    var middlePressID: TabID?
    var pressedNewTab = false
    /// Press-and-hold on + opens the new tab menu (`TabNewTabHold`).
    private(set) lazy var newTabHold = TabNewTabHold(strip: self)
    /// Whether the plus shows (pointer, open menu, VoiceOver focus): the
    /// strip's inputs to `reveal` (HoverReveal, R120).
    var buttonReveal = TabStripButtonReveal() {
        didSet { reveal.sync(buttonReveal, from: oldValue) }
    }
    private(set) lazy var reveal = TabStripRevealController(strip: self)
    /// Strip elements (the strip, tab elements, the plus) VoiceOver focuses now.
    var accessibilityFocusedElements: Set<ObjectIdentifier> = []
    /// Open menus keep the trailing buttons (`TabMenuTracking`).
    private(set) lazy var menuTracking = TabMenuTracking(strip: self)

    typealias Drag = TabStripDrag
    var press: TabStripPress?
    var drag: TabStripDrag? { didSet { syncNewTabControlsVisibility() } }
    /// Order shown after a local reorder until the model's order changes.
    var orderOverride: [TabID]?
    let reorderSettle = DemandTimer(owner: "TabStrip.reorderSettle")  // ends a reorder the model never shows
    /// Tab torn out of this strip and handed to the App's drag session. Its
    /// slot stays collapsed until the model drops it or the App restores it.
    var detachedID: TabID? { didSet { syncNewTabControlsVisibility() } }
    /// The other selected tabs of a multi-tab drag: hidden while it runs (stacked under the
    /// dragged tab), shown again at the drop.
    var dragCompanions: Set<TabID> = []
    /// A multi-tab drop's order: it stays shown while the App lands it one move at a time.
    var multiReorderTarget: [TabID]?
    private(set) lazy var selectionEscape = TabSelectionEscapeMonitor(strip: self)
    /// Display index of the phantom gap shown for an external drag.
    var dropPlaceholderIndex: Int? { didSet { syncNewTabControlsVisibility() } }
    /// Pointer of the external drag, in view coordinates, for edge autoscroll.
    var phantomPoint: CGPoint? { didSet { syncNewTabControlsVisibility() } }
    private(set) lazy var escapeMonitor = TabDragEscapeMonitor(strip: self)
    /// A dropped tab keeps the placeholder's geometry when it arrives.
    var pendingDrop: (id: TabID, x: CGFloat, width: CGFloat)?
    /// Identifies the committed drop whose result may still roll back this strip.
    var dropCommitID: UUID?
    /// Group the phantom gap belongs to (a dropped tab would join it).
    var dropPlaceholderGroup: TabGroupID?
    static let placeholderID = TabID("__cmux.tabs.drop-placeholder__")
    // MARK: - Init

    public init(model: TabStripModel, background: Background = .none, isPaneTabRow: Bool = true) {
        self.isPaneTabRow = isPaneTabRow
        self.model = model
        super.init(frame: CGRect(x: 0, y: 0, width: 600, height: Self.preferredHeight))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        hoverCard.strip = self

        switch background {
        case .none:
            addSubview(contentView)
        case .glass:
            // Concentric corners: the strip radius is the tab radius plus the inset around tabs.
            let glass = Glass.makePanel(content: contentView, cornerRadius: metrics.cornerRadius + metrics.stripVerticalPadding)
            glass.translatesAutoresizingMaskIntoConstraints = true
            addSubview(glass)
            glassView = glass
        }
        contentView.wantsLayer = true
        tabsClip.wantsLayer = true
        tabsClip.layer?.masksToBounds = true
        scrollingLayer.masksToBounds = true
        scrollingLayer.actions = ["bounds": NSNull(), "position": NSNull(), "sublayers": NSNull()]
        tabsClip.layer?.addSublayer(scrollingLayer)
        tabsClip.layer?.addSublayer(pinnedDivider)
        contentView.addSubview(tabsClip)
        contentView.addSubview(newTabButton)
        contentView.addSubview(newTabMenuButton)
        newTabMenuButton.isHidden = !showsTypeChooser || !model.showsNewTabButton
        newTabMenuButton.onPress = { [weak self] in
            guard let self else { return }
            showNewTabMenu(anchor: newTabMenuButton)
        }
        newTabButton.onPress = { [weak self] in
            guard let self else { return }
            if opensNewTabMenuOnPress { showNewTabMenu() }
            else { model.send(.newTab(after: nil)) }
        }
        // The split look's two segments tint together: either one under the pointer gives the other its soft fill.
        newTabButton.onHoverChange = { [weak self, weak newTabMenuButton] hovering in
            newTabMenuButton?.siblingHovered = hovering
            self?.updateChooserReveal()
        }
        newTabMenuButton.onHoverChange = { [weak self, weak newTabButton] hovering in
            newTabButton?.siblingHovered = hovering
            self?.updateChooserReveal()
        }
        newTabButton.onAccessibilityFocus = { [weak self, weak newTabButton] focused in
            guard let newTabButton else { return }
            self?.noteAccessibilityFocus(ObjectIdentifier(newTabButton), focused)
        }
        newTabMenuButton.onAccessibilityFocus = { [weak self, weak newTabMenuButton] focused in
            guard let newTabMenuButton else { return }
            self?.noteAccessibilityFocus(ObjectIdentifier(newTabMenuButton), focused)
        }
        reveal.install()
        groupEditor.onCommand = { [weak self] command in self?.model.send(.group(command)) }
        groupEditor.onMore = { [weak self] id in self?.showGroupMenu(for: id) }

        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(Strings.axStrip)
        setAccessibilityIdentifier("cmux.tabs.strip")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated public override var isFlipped: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Keyboard navigation (the key view loop, Full Keyboard Access) may focus the strip, where F2
    /// renames the selected tab (#17188). A click never does: the window would make the strip first
    /// responder on mouse-down and the focus model would move the keyboard back to the content, one
    /// responder hop per tab click; the keyboard stays where it is. While an inline rename edits, a
    /// click in the strip still takes the keyboard, which ends (commits) the rename.
    public override var acceptsFirstResponder: Bool {
        if inlineRename.field != nil { return true }
        return switch NSApp.currentEvent?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: false
        default: true
        }
    }

    /// F2 starts the same inline editor as a screen-tab double-click. The
    /// strip owns this path so pane tabs and screen tabs share one editor.
    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if event.keyCode == 120, flags.isEmpty, let selectedID = model.selectedID {
            beginInlineRename(selectedID)
            return
        }
        super.keyDown(with: event)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.stripHeight)
    }

    // Every event is handled here, never by a tab subview.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    /// VoiceOver on the strip itself reveals the plus (`noteAccessibilityFocus`).
    public override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        super.setAccessibilityFocused(accessibilityFocused)
        noteAccessibilityFocus(ObjectIdentifier(self), accessibilityFocused)
    }

    public override func accessibilityChildren() -> [Any]? {
        var children: [Any] = []
        for slot in result.slots where !slot.isCollapsed {
            if let group = slot.id.chipGroupID, let chip = groups.chips[group] {
                children.append(chip.accessibility)
            } else if let cell = cells[slot.id] {
                children.append(cell.accessibility)
            }
        }
        if !newTabButton.isHidden { children.append(newTabButton) }
        if !newTabMenuButton.isHidden { children.append(newTabMenuButton) }
        return children
    }

    // MARK: - Lifecycle

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // A move to another window (or none) ends this strip's card only.
        if newWindow !== window { syncShown(false) }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncShown()
        if window != nil {
            applyTokens(animated: false)
            startObserving()
            startObservingTokens()
            frameFixture.start()
            sync(fromModel: true)
        } else {
            observationTask?.cancel()
            observationTask = nil
            tokenObservationTask?.cancel()
            tokenObservationTask = nil
            frameFixture.stop()
            motionClock?.stop(self)
            motionClock = nil
            endPointerState()
        }
    }

    /// The strip leaves sight (its window, or hidden in it): its editor panel and pointer
    /// state end, since it gets no exit while hidden. Closing mode belongs to this window's
    /// pointer; the strip shown again lays out fully.
    private func endPointerState() {
        groupEditor.hide()
        groups.holdTask?.cancel()
        escapeMonitor.remove()
        selectionEscape.remove()
        closingWatch.end()
        closingModeWidth = nil
        menuTracking.end()
        _ = newTabHold.end()
        pressedNewTab = false
        newTabButton.isPressed = false
        buttonReveal.pointerInStrip = false
    }

    public override func viewDidHide() {
        super.viewDidHide()
        syncShown(false)
        // The flush corner's tab row draws only while no shown pane hides its strip (vertical tabs hide it).
        if isPaneTabRow, CornerFlush.current.isOn { CornerFlushChrome.stripDidChange(self) }
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        syncShown()
        if isPaneTabRow, CornerFlush.current.isOn { CornerFlushChrome.stripDidChange(self) }
    }

    /// The window-wide fan-outs (hover-card hit tests, main and occlusion changes) reach only a
    /// shown strip: a hidden one (a parked workspace, still in its window, or a hidden screen bar)
    /// is not in them, and an appearance or scale change waits until it shows. Showing re-reads
    /// the window's state and applies, without motion, the model changes that came while hidden
    /// (``syncFromModel()`` lays nothing out out of sight).
    func syncShown(_ shown: Bool? = nil) {
        let shown = shown ?? (window != nil && !isHiddenOrHasHiddenAncestor)
        guard shown != isShownInWindow else { return }
        isShownInWindow = shown
        hoverCards.unregister(hoverCard)
        windowMain.observe(shown ? window : nil) { [weak self] isMain in self?.cells.values.forEach { $0.isWindowMain = isMain }; PaneTabRowFieldRow.relay(from: self) }
        windowVisibility.observe(shown ? window : nil) { [weak self] visible in self?.cells.values.forEach { $0.isWindowVisible = visible } }
        for cell in cells.values { cell.isStripShown = shown }
        guard shown else {
            if window != nil { endPointerState() }
            return
        }
        // What changed while out of sight lands at once in its final place: nobody saw it move.
        if syncHold.takeOwedSync() {
            layOutPaneIfOneTabChanged()
            sync(fromModel: true, animating: false)
        }
        hoverCards.register(hoverCard)
        applyMultiSelection()
        if appearanceIsStale {
            appearanceIsStale = false
            applyAppearance()
            applyFrames()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard isShownInWindow || window == nil else {
            appearanceIsStale = true
            return
        }
        applyAppearance()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard isShownInWindow || window == nil else {
            appearanceIsStale = true
            return
        }
        applyAppearance()
        applyFrames()
    }

    /// Layers do not inherit theme scope or scale; push both (re-applies colors).
    func applyAppearance() {
        let scope = themeScope
        let scale = window?.backingScaleFactor ?? 2
        for cell in cells.values {
            cell.themeScope = scope
            cell.scale = scale
        }
        for chip in groups.chips.values {
            chip.themeScope = scope
            chip.scale = scale
        }
        for band in groups.bands.values { band.themeScope = scope }
        applyPinnedDividerColor()
        updateInCardTone()
        hoverCard.themeChanged()
    }

    /// Debug `tabs.chevronOnHover` (on by default, Lucas 2026-11-12): the ⌄ shows only while the + or the ⌄ is under
    /// the pointer or a new-tab menu is open. It shows inside the +'s box (``chooserInsidePlus``): the + leans to the
    /// box's leading side while it shows, and no tab or button moves.
    func updateChooserReveal() {
        newTabMenuButton.inline = chooserInsidePlus
        defer { newTabButton.glyphLean = chooserInsidePlus && newTabMenuButton.alphaValue > 0 ? (insideChooserWidth / 2).rounded() : 0 }
        // A ⌄ in the strip's reveal fades with the + (`tabs.chevronOnHover` off, `tabs.plusButton` hover): its alpha is
        // the reveal's, so setting it here would show it at rest beside a hidden +.
        guard HoverReveal.owner(of: newTabMenuButton) == nil else { return }
        let reveal = Self.revealsChooser(onHoverOnly: TabTunables.chevronOnHover.value,
                                         plusHovered: newTabButton.isHovered, chooserHovered: newTabMenuButton.isHovered,
                                         menuOpen: newTabButton.isMenuOpen || newTabMenuButton.isHighlighted,
                                         accessibilityFocused: !accessibilityFocusedElements.isEmpty)
        newTabMenuButton.alphaValue = reveal ? 1 : 0
    }

    /// Whether the ⌄ shows (``updateChooserReveal``): always, unless it shows only on hover.
    nonisolated static func revealsChooser(onHoverOnly: Bool, plusHovered: Bool, chooserHovered: Bool, menuOpen: Bool,
                                          accessibilityFocused: Bool = false) -> Bool {
        !onHoverOnly || plusHovered || chooserHovered || menuOpen || accessibilityFocused
    }

    func applyTokens(animated: Bool) {
        metrics = customMetrics ?? TabStripMetrics()
        if opensNewTabMenuOnPress { metrics.newTabButtonWidth += Metrics.space4 }
        trailingButtons = TabTunables.effectiveTrailingButtons
        newTabButton.hoverStyle = trailingButtons.hoverStyle
        newTabButton.splitSegment = showsTypeChooser && trailingButtons == .split && !chooserInsidePlus
        newTabMenuButton.style = trailingButtons
        syncNewTabControlsVisibility()
        updateChooserReveal()
        hoverCard.tokensChanged()
        geometryDidChange()
        let font = Typography.tabTitle
        for cell in cells.values {
            cell.metrics = metrics
            cell.titleFont = font
        }
        for chip in groups.chips.values {
            chip.metrics = metrics
            chip.font = Typography.caption
        }
        groupEditor.hide()
        newTabButton.needsLayout = true
        glassView?.cornerRadius = metrics.cornerRadius + metrics.stripVerticalPadding
        invalidateIntrinsicContentSize()
        lastViewportWidth = -1
        needsLayout = true
        layoutSubtreeIfNeeded()
        relayout(animated: animated && !reduceMotion)
    }

    public override func layout() {
        super.layout()
        glassView?.frame = bounds
        if glassView == nil { contentView.frame = bounds }
        let scale = window?.backingScaleFactor ?? 2
        let edges = PaneEdgeLineCover.stripEdges(for: self, isPaneTabRow: isPaneTabRow, endGap: metrics.endGap(scale: scale), scale: scale)
        appliedEdgeLineCover = edges.cover
        windowControlsInset = computeWindowControlsInset()
        let top = computeTabTop(); if top != appliedTabTop { appliedTabTop = top; PaneTabRowFieldRow.relay(from: self) } // a field in the tab row sits on the tabs' top
        let viewport = max(0, bounds.width - edges.leading - edges.trailing - titlebarTrailingRoom - windowControlsInset - (model.showsNewTabButton ? newTabLeadingGap + newTabControlsWidth : 0))
        tabsClip.frame = CGRect(x: edges.leading + windowControlsInset, y: 0, width: viewport, height: bounds.height)
        if viewport != lastViewportWidth {
            // FRAME OWNER S1: the width is the pane's of this frame tick (a window resize, a split, a pane spring), so the tabs
            // take it at once, with no move of their own; a close in flight keeps its own move and its closing tab (cx-y2uf5).
            // A narrower strip (a split) keeps the selected tab in view.
            followWidth(narrower: viewport < lastViewportWidth)
            lastViewportWidth = viewport
        } else {
            applyFrames()
        }
    }

    /// Its own tracking area only where no layout screen serves it (``PanePointerFollowing``, `TabStripView+Pointer`): in a
    /// pane the screen's one area delivers its pointer, so a strip that moves with its pane costs AppKit no tracking-area
    /// work (RESIZE MAIN BUDGET, PaneMotionPointerAreasTests).
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        trackingArea = nil
        if !isServedByPanePointerArea {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }
        closingWatch.updateTracking()
    }

    /// Movement snaps: Reduce Motion, `ui.animationSpeed` "off" or a live resize of the strip's window.
    var reduceMotion: Bool { !Motion.tabs.animatesMovement(in: window) }

    var viewportWidth: CGFloat { tabsClip.bounds.width }

    /// The tabs' top as the last layout applied it (``computeTabTop()``), so every frame drawn between layouts agrees.
    public var tabTop: CGFloat { appliedTabTop ?? computeTabTop() }
}
