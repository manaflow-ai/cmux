import AppKit
import CmuxNextDesign

/// The space switcher at the bottom of the sidebar or under its titlebar row
/// (`sidebar.spacesPosition`, R109). Each profile keeps its name, optional
/// icon and tonal color in the shared daemon model.
///
/// cx-5k3r (Lawrence 2026-10-08, "center spaces in bottom; spaces should
/// show better"): the strip is centered on the sidebar, each space shows its
/// icon, emoji or initial in its color, the current space sits on a
/// selection-fill chip that slides to the new space on a switch, and the "+"
/// always sits right after the last space, in a slot the strip always leaves
/// free, so it never moves the strip (Lawrence 2026-10-21; Leo 2026-11-03: at
/// rest too, never a dot that turns into a "+" on hover).
/// Too many spaces narrow the slots, then turn compact (small dots, the
/// current one full), then scroll to keep the current one in view with the
/// "+" pinned on the trailing edge. Layers, back to front: the hover chip (this view),
/// the current-space chip (`indicator`), the marks (`marks`).
final class ProfileBarView: NSView {
    let model: SidebarModel
    var contextMenuProvider: ((SidebarContextTarget) -> NSMenu?)?

    private(set) var hovered: Int?
    private var hoverTrackingArea: NSTrackingArea?
    private var pressedSlot: Int?
    private var pressedProfile: ProfileKey?
    /// A press belongs to the Space under the pointer at mouse-down, even before a drag begins.
    var pressed: Int? {
        guard let index = pressedSlot, index != Self.plusIndex else { return pressedSlot }
        guard model.profiles.indices.contains(index), model.profiles[index].id == pressedProfile else { return nil }
        return index
    }
    /// Where the press on a space started (bar coordinates): a move past the threshold drags its dot.
    var pressPoint: NSPoint?
    /// The press now down showed its space (`switchOnPress`): its release is no click.
    private var pressSwitched = false
    /// The space this window showed before that press; a tear-off of the dot gives it back (`dropDot`).
    var pressOrigin: ProfileKey?
    /// The space dot being dragged (`ProfileBarView+DotDrag`); nil otherwise.
    var dotDrag: ProfileBarDotDrag?
    private var swipeTracker = ProfileSwipeTracker()
    private var wheel = SpaceWheelPager()
    private var gate = SpaceSwipeGate()
    static let plusIndex = -1

    /// The current space's chip; it slides on a switch.
    let indicator = ProfileBarLayerView()
    /// The spaces' marks and the "+".
    let marks = ProfileBarLayerView()

    /// Called once for a qualifying horizontal trackpad swipe over the bar.
    var onHorizontalSwipe: ((Int) -> Void)?
    /// A horizontal trackpad gesture over the bar, 1:1 like over the list
    /// (`SidebarScrollView.onHorizontalScroll`). When set, it replaces the
    /// one-step swipe.
    var onHorizontalScroll: ((ProfileSwipeTracker.Phase, CGFloat, TimeInterval) -> Void)?
    /// A mouse wheel notch over the bar, either axis: -1 or +1.
    var onWheelPage: ((Int) -> Void)?

    /// Gallery toggle: on a scrolled strip the "+" rides the end of the dots
    /// instead of staying pinned on the trailing edge (the shipped choice).
    var plusRidesContent = false { didSet { if plusRidesContent != oldValue { relayout() } } }
    /// `sidebar.spaceSwitcher` for galleries and tests; nil reads the Debug Settings tunable.
    var switcherStyleOverride: SpaceSwitcherStyle? { didSet { relayout() } }
    /// Shows a switcher menu at a mark (tests capture it); nil pops it up under the pointer's mark.
    var presentMenu: ((NSMenu, NSRect) -> Void)?
    /// A switcher menu opened (true) or closed: the sidebar keeps its hover chrome revealed meanwhile.
    var onMenuOpenChange: ((Bool) -> Void)?
    /// The mark whose switcher menu is open: it stays lit until the menu closes.
    var menuOpenIndex: Int?
    /// Which spaces other windows show (the App's windows fill it, `SpaceWindowMarks.install`) and how its choices run.
    let windowMarks = SpaceWindowMarks()
    /// Redraws the window marks when another window switches space or the tunable changes.
    var markObservation: Task<Void, Never>?

    init(model: SidebarModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(Strings.profiles)
        setAccessibilityIdentifier("cmux.sidebar.spaces")
        indicator.onDraw = { [weak self] _ in self?.drawIndicator() }
        marks.onDraw = { [weak self] _ in self?.drawMarks() }
        indicator.isHidden = true
        marks.autoresizingMask = [.width, .height]
        addSubview(indicator)
        addSubview(marks)
    }

    /// The window marks observe only while the bar is in a window: leaving it stops the observation.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        markObservation?.cancel()
        markObservation = window == nil ? nil : observeWindowMarks()
        windowMarks.isActive = window != nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    /// Like every sidebar control, the first click on a window that is not
    /// key switches the space instead of only activating the window (cx-i3ra).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    /// The pointer is over the bar. Nothing changes for it alone: only the
    /// slot directly under the pointer shows a hover chip (Leo 2026-11-03).
    private(set) var isPointerInside = false

    /// The strip never starts before this x (nil: the sidebar's horizontal
    /// inset). In the footer row the bar itself starts after the profile
    /// control, so the row passes 0.
    var leadingInset: CGFloat? { didSet { if leadingInset != oldValue { noteGeometryChange() } } }
    /// The x the strip centers on, in this bar's coordinates (nil: the bar's
    /// middle). The sidebar passes its own middle, so the strip is centered
    /// on the sidebar even when the bar starts after the profile control.
    var centerX: CGFloat? { didSet { if centerX != oldValue { noteGeometryChange() } } }

    /// Where every space and the "+" sit now.
    var strip: SpaceStrip {
        // A user-set pitch stays the same as the row fills and starts scrolling.
        let fixedSpacing = DesignSettings.shared.overrides[.spaceButtonSpacing] != nil
        let leading = min(bounds.width, max(0, leadingInset ?? SidebarStyle.horizontalInset))
        // Footer controls can leave less space than one full dot and the plus. Keep both reachable.
        let available = bounds.width - leading
        let slot = min(Metrics.roomDotSlot, model.profiles.isEmpty ? available : available / 2)
        return ProfileBarLogic.strip(count: model.profiles.count, active: activeIndex, width: Double(bounds.width),
                                     center: Double(centerX ?? bounds.width / 2),
                                     minLeading: Double(leading),
                                     slot: Double(slot), plus: Double(slot),
                                     fullMinimum: Double(fixedSpacing ? slot : slot * 0.75),
                                     compactMinimum: Double(fixedSpacing ? slot : Metrics.roomDotDiameter + Metrics.space1),
                                     plusRidesContent: plusRidesContent)
    }

    var activeIndex: Int? { model.profiles.firstIndex { $0.id == model.activeProfileID } }

    var cachedMarkSymbols: [MarkSymbolKey: NSImage] = [:]
    var cachedEmojiSizes: [EmojiSizeKey: NSSize] = [:]
    var resolveTintedSymbol: @MainActor (String, String?, CGFloat, NSFont.Weight, NSColor) -> NSImage? = ProfileBarView.makeTintedSymbol
    var measureEmojiSize: @MainActor (String, NSFont) -> NSSize = { emoji, font in
        emoji.size(withAttributes: [.font: font])
    }

    /// The slots as last placed (`slotRects`): a swipe asks for them each frame, and each ask runs the strip rules.
    var slotCache: (key: SlotKey, rects: [NSRect])?
    /// The current space's chip rect for its slot (`indicatorRect`).
    var chipCache: (slot: NSRect, rect: NSRect)?
    /// What the strip showed at the last refresh: a new or removed space moves the dots from there (`animateStripChange`).
    var shownStrip: ShownStrip?
    /// The dots as layers of their own while a new or removed space moves them; nil otherwise.
    var stripChange: StripChange?

    /// Suppresses per-property `relayout()` calls while ``place(frame:leadingInset:centerX:refresh:)``
    /// updates `leadingInset`, `frame`, and `centerX` together in one pass.
    private var batchingPlacement = false
    private var placementChanged = false
    /// Count of `relayout()` passes run (tests verify batched placement does not repeat work).
    private(set) var relayoutCount = 0

    private func noteGeometryChange() {
        if batchingPlacement {
            placementChanged = true
        } else {
            relayout()
        }
    }

    /// Updates `leadingInset`, `frame`, and `centerX` together so a sidebar layout pass triggers at
    /// most one `relayout()` (or one `refresh()` when `needsRefresh` is true) instead of up to four.
    func place(frame newFrame: NSRect, leadingInset newLeading: CGFloat?, centerX newCenterX: CGFloat?, refresh needsRefresh: Bool) {
        batchingPlacement = true
        placementChanged = false
        leadingInset = newLeading
        if frame != newFrame { frame = newFrame }
        centerX = newCenterX
        let changed = placementChanged
        batchingPlacement = false
        placementChanged = false
        if needsRefresh {
            if changed { slotCache = nil }
            refresh()
        } else if changed {
            relayout()
        }
    }

    private func relayout() {
        relayoutCount &+= 1
        slotCache = nil
        // A size or inset change places the same spaces anew: nothing to move them from.
        if shownStrip.map({ $0.profiles.map(\.id) == model.profiles.map(\.id) }) ?? false {
            shownStrip = ShownStrip(profiles: model.profiles, rects: slotRects())
        }
        needsDisplay = true
        marks.needsDisplay = true
        placeIndicator(animated: false)
        rebuildToolTips()
        rebuildAccessibility()
    }

    override func layout() {
        super.layout()
        slotCache = nil // a design token change lays the bar out
        marks.frame = bounds
        placeIndicator(animated: false)
        // Slots that moved with no setter call and no new size move the regions too (the sidebar's `render` asks for
        // this layout when a token of the switcher changes).
        if slotRects() != regionSlots { relayout() }
    }

    /// The slots follow the bar's size (`strip`, `slotRects`): a new size draws the marks and makes the tooltips and
    /// the accessibility elements for the new slots, as a new inset does. A move alone changes nothing in the bar,
    /// so a window resize step that only moves it costs no draw and no rebuild.
    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        if frame.size != old { noteGeometryChange() }
    }

    /// The slots the tooltips and the accessibility elements were last made for.
    private var regionSlots: [NSRect] = []

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            if let chip = hoverChip {
                chip.fill.setFill()
                let radius = SidebarStyle.rowCornerRadius
                NSBezierPath(roundedRect: chip.rect, xRadius: radius, yRadius: radius).fill()
            }
        }
    }

    // theme-scoped: marks.draw runs inside the bar's theme scope
    private func drawMarks() {
        performWithTheme {
            let rects = slotRects()
            let strip = strip
            for offset in drawnDotIndices(in: rects) {
                let profile = model.profiles[offset]
                let active = profile.id == model.activeProfileID
                draw(profile: profile, in: rects[offset], active: active, hovered: hovered == offset,
                     compact: strip.compact && !active, emphasis: PagingChip.emphasis(self, offset, rects: rects))
                drawWindowMark(for: profile, in: rects[offset], compact: strip.compact && !active)
            }
            if plusIsDrawn(in: rects[model.profiles.count]) { drawPlus(in: rects[model.profiles.count]) }
        }
    }

    /// The space the bar last drew as active: a change slides the chip.
    var shownActive: ProfileKey?

    /// The chip's shift along the strip while the sidebar's pages move (`SidebarSpacePaging`, `SpaceChipShift`), in
    /// points; 0 at rest.
    var pagingShift: CGFloat = 0

    func refresh() {
        // A switch slides the current-space chip and crossfades the marks'
        // opacity; no mark moves while the strip fits (Leo 2026-10-07: no
        // size or position jump). Reduce Motion snaps.
        let switched = model.activeProfileID != shownActive && shownActive != nil
        // A swipe's switch: the chip is where the pages took it, over the new space's dot, and stays there.
        if switched { pagingShift = 0 }
        // A new or removed space: the dots move one by one to the re-centered strip, the chip with them.
        let ids = Set(model.profiles.map(\.id))
        let stripChanged = shownStrip.map { Set($0.profiles.map(\.id)) != ids } ?? false
        if stripChanged, let shownStrip { animateStripChange(from: shownStrip) } else if switched { restyleStripChange() }
        shownStrip = ShownStrip(profiles: model.profiles, rects: slotRects())
        if model.activeProfileID != shownActive {
            shownActive = model.activeProfileID
            if switched, !stripChanged, let layer = marks.layer, let old = layer.contents {
                marks.display()
                if let new = layer.contents { _ = Motion.sidebar.set(layer, "contents", to: new, fade: .crossfade, from: old) }
            }
        }
        needsDisplay = true
        marks.needsDisplay = true
        placeIndicator(animated: switched || stripChanged)
        rebuildToolTips()
        rebuildAccessibility()
    }

    private func rebuildToolTips() {
        let rects = slotRects()
        regionSlots = rects
        var regions: [(rect: NSRect, text: String)] = drawnDotIndices(in: rects).map { offset in
            let profile = model.profiles[offset]
            let name = profile.iconIsEmoji ? [profile.icon, profile.name].compactMap(\.self).joined(separator: " ") : profile.name
            return (rects[offset], windowMarkLabel(name, for: profile))
        }
        if plusIsDrawn(in: rects[model.profiles.count]) { regions.append((rects[model.profiles.count], Strings.newProfile)) }
        setThemedToolTipRegions(regions)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&hoverTrackingArea, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways])
    }

    override func mouseMoved(with event: NSEvent) { setHovered(interactionIndex(at: convert(event.locationInWindow, from: nil))) }
    override func mouseEntered(with event: NSEvent) { isPointerInside = true }

    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
        isPointerInside = false
    }

    /// The pointer entered or left (tests and the hover state of a drag).
    func setPointerInside(_ inside: Bool) { isPointerInside = inside }

    func setHovered(_ value: Int?) {
        // A mark whose menu is open stays lit until it closes (rulebook: hover-revealed controls stay lit).
        let value = menuOpenIndex ?? value
        guard hovered != value else { return }
        hovered = value
        needsDisplay = true
        marks.needsDisplay = true
    }

    /// The hovered space's background (F2): its rect and fill; nil when no
    /// space is hovered.
    var hoverChip: (rect: NSRect, fill: NSColor)? {
        guard let hovered else { return nil }
        let rects = slotRects()
        let index = hovered == Self.plusIndex ? model.profiles.count : hovered
        let plus = rects[model.profiles.count]
        if hovered == Self.plusIndex {
            guard plusIsDrawn(in: plus) else { return nil }
        } else {
            guard model.profiles.indices.contains(index),
                  dotIsDrawn(in: rects[index], range: visibleDotRange(plus: plus)) else { return nil }
        }
        let fill = performWithTheme { pressed == hovered ? Palette.pressedFill : Palette.hoverFill }
        return (ProfileBarLogic.chipRect(slot: rects[index], inset: Metrics.space1), fill)
    }

    /// A press on a space (tests; the mouse sets it in `mouseDown`).
    func setPressed(_ value: Int?) {
        pressedSlot = value
        pressedProfile = value.flatMap { model.profiles.indices.contains($0) ? model.profiles[$0].id : nil }
        needsDisplay = true
    }

    /// A press on another space shows it now, in the press's own turn, as a browser activates a tab on
    /// mouse-down (Lawrence 2026-11-10: "when i mousedown on switching space, it instantly switches"). The
    /// press stays down on the dot: past the threshold it drags the now current space. What a click answers
    /// with a menu or with another window, and the "+", wait for the release (`mouseUp`).
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressPoint = point
        let index = interactionIndex(at: point)
        setPressed(index)
        let shown = model.activeProfileID
        pressSwitched = index.map { switchOnPress($0, option: event.modifierFlags.contains(.option)) } ?? false
        pressOrigin = pressSwitched ? shown : nil
    }

    /// A press on a space that moves drags its dot to reorder the spaces (`ProfileBarView+DotDrag`).
    override func mouseDragged(with event: NSEvent) {
        dragDot(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            setPressed(nil)
            pressPoint = nil
            pressSwitched = false
            pressOrigin = nil
        }
        // A dragged dot drops (over the footer band it moves its space); the release is no click.
        if dropDot() { return }
        // A press that switched is done: its release is not a click on the space it made current.
        guard !pressSwitched, let pressed, pressed == interactionIndex(at: convert(event.locationInWindow, from: nil)) else { return }
        activate(pressed, option: event.modifierFlags.contains(.option))
    }

    /// The bar is the pager's dots: a trackpad pages over it like over the
    /// list, and a mouse wheel pages on either axis (nothing here scrolls).
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, let phase = ProfileSwipeTracker.Phase(event) else {
            if let onWheelPage, !event.hasPreciseScrollingDeltas {
                switch wheel.feed(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, time: event.timestamp, pagesVertically: true) {
                case .pass, .hold: return
                case .page(let step): return onWheelPage(step)
                }
            }
            super.scrollWheel(with: event)
            return
        }
        let step = swipeTracker.feed(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY), phase: phase)
        let paged = onHorizontalScroll == nil ? nil : gate.feed(phase, horizontal: swipeTracker.isHorizontal)
        if let onHorizontalScroll {
            // A sideways gesture pages every event to its end (`SpaceSwipeGate`).
            if let paged { onHorizontalScroll(paged, paged == .ended ? 0 : event.scrollingDeltaX, event.timestamp) }
        } else if let step {
            onHorizontalSwipe?(step)
        }
        if paged == nil, !swipeTracker.isHorizontal { super.scrollWheel(with: event) }
    }

    /// A click on a mark (the release of a press that did not switch, or an accessibility press): the "+"
    /// makes a space; a space switches here, or, when another window shows it, offers Go to Window / Move Here
    /// (`SpaceSwitcherLogic.click`, `ProfileBarView+Windows`).
    func activate(_ index: Int, option: Bool = false) {
        if index == Self.plusIndex { return model.send(.newProfile) }
        guard model.profiles.indices.contains(index) else { return }
        click(index, option: option)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // The + has no menu; a space's dot opens its space's.
        guard let index = interactionIndex(at: convert(event.locationInWindow, from: nil)), index >= 0 else { return nil }
        return NSMenu.withoutSystemItems(contextMenuProvider?(.profile(model.profiles[index].id)))
    }

    // MARK: Accessibility

    private func rebuildAccessibility() {
        let rects = slotRects()
        var children: [NSAccessibilityElement] = model.profiles.enumerated().map { offset, profile in
            let active = profile.id == model.activeProfileID
            let element = ProfileDotElement(label: windowMarkLabel(active ? Strings.profileCurrent(profile.name) : profile.name, for: profile),
                                            frame: rects[offset], parent: self) { [weak self, id = profile.id] in
                guard let self, let index = model.profiles.firstIndex(where: { $0.id == id }) else { return false }
                activate(index)
                return true
            }
            element.setAccessibilityIdentifier("cmux.sidebar.space.\(profile.id.rawValue)")
            element.setAccessibilitySelected(active)
            return element
        }
        let plus = ProfileDotElement(label: Strings.newProfile, frame: rects[model.profiles.count], parent: self) { [weak self] in
            guard let self else { return false }
            activate(Self.plusIndex)
            return true
        }
        plus.setAccessibilityIdentifier("cmux.sidebar.space.new")
        children.append(plus)
        setAccessibilityChildren(children)
    }
}
