import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import CmuxNextDesign
import CmuxNextIcons

/// Borderless icon button with gray hover and press fills (no accent color).
final class ChromeIconButton: ClickableButton, GlassMenuAnchorControl {
    private let density = DensityBinding()
    struct IconKey: Hashable { let icon: IconName; let size: CGFloat }
    struct FillPaintState: Equatable { let alpha: CGFloat; let fillColor: CGColor; let tintColor: CGColor }

    /// The pack icon the button draws (`BrowserToolbarReport.icons`).
    private(set) var iconName = IconName.placeholder
    private var iconLabel = ""
    private var appliedBackingScale: CGFloat?
    private var cachedIcons: (entries: [IconKey: NSImage], order: [IconKey], head: Int) = ([:], [], 0)
    private(set) var appliedIconKey: IconKey?
    private var appliedIconLabel: String?
    private(set) var appliedFillState: FillPaintState?
    private var cachedRingPath: (bounds: CGRect, isFlipped: Bool, path: CGPath)?
    /// Where the pointer is now (`OmnibarPointer`); a disabled button shows none.
    private var hover: PointerHover?
    var isHovering: Bool { hover?.isHovering ?? false }

    /// Toolbar buttons use the omnibar geometry (`OmnibarStyle`); others the
    /// compact overlay size.
    private let isToolbar: Bool
    /// False where the tooltip would only repeat the icon's name (Back, Forward,
    /// Reload/Stop, More: Lawrence 2026-10-13). The accessibility label stays.
    var showsToolTip: Bool {
        didSet { if showsToolTip != oldValue { themedToolTip = showsToolTip ? iconLabel : nil } }
    }
    /// A menu for right-click and long-press (Back / Forward entries).
    var menuProvider: (() -> NSMenu?)?
    /// A middle click (button 2) released on the enabled button (Back and Forward open their entry in a new tab).
    /// Without it a middle click goes on up the responder chain, as on any button.
    var onMiddleClick: ((NSEvent) -> Void)?
    var onPointerEnter: (() -> Void)?  // the pointer came onto it (the Extensions button's bubble is made then)
    var onDensityChange: (() -> Void)?  // the density changed (the profile button sizes its avatar again)
    private let holdTimer = DemandTimer(owner: "ChromeIconButton.hold")
    private var showedHoldMenu = false
    /// A press opens the button's menu at once instead of on the release (the toolbar's media,
    /// Downloads, profile, theme and More), as a pop-up button's `NSMenu` and Chrome's toolbar menus do,
    /// so press, drag onto a row and release picks it (Leo: "so he click and hold on the context menu
    /// start and then it goes over and then release should go"). A native menu tracks the held press
    /// itself; a glass one follows it through ``pressTracker``.
    var opensOnPress = false
    /// The glass menu this button's held press opened (``GlassMenu/trackPress(_:)``): the button keeps
    /// the mouse, so it hands the press's drags and its release on. Cleared at each press and release.
    var pressTracker: ((NSEvent) -> Void)?
    /// Whether a press that opened the menu (``opensOnPress``) is still held.
    private(set) var holdsPress = false

    init(icon: IconName, label: String, action: Selector?, target: AnyObject?, toolbar: Bool = false, toolTip: Bool = true) {
        isToolbar = toolbar
        showsToolTip = toolTip
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        iconName = icon
        iconLabel = label
        self.action = action
        self.target = target
        themedToolTip = showsToolTip ? label : nil
        setAccessibilityLabel(label)
        wantsLayer = true
        NSLayoutConstraint.activate([
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { [weak self] in self?.side(toolbar: toolbar) ?? 0 },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { [weak self] in self?.side(toolbar: toolbar) ?? 0 },
        ])
        density.update { [weak self] in
            guard let self else { return }
            // The tab's ratio on its own side (Lucas 2026-11-15: one shape at every density).
            let radius = OmnibarStyle.toolbarButtonCornerRadius(for: self, isToolbar: toolbar, side: side(toolbar: toolbar))
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            applyIcon()
            onDensityChange?(); updateFill()
        }
        density.start()
        hover = PointerHover(self) { [weak self] in self?.updateFill(animated: true); if $0 { self?.onPointerEnter?() } }
        hover?.isHoverable = { [weak self] in self?.isEnabled ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The button's side: a toolbar button's on the window's pixels (square on a 1x display too), else the overlay's.
    private func side(toolbar: Bool) -> CGFloat {
        toolbar ? OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: self)) : BrowserMetrics.controlHeight
    }

    /// A move to a screen with another scale snaps the side again.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = OmnibarStyle.scale(of: self)
        guard appliedBackingScale != scale else { return }
        appliedBackingScale = scale
        density.reapply()
    }

    /// Unchanged icon and label keep the current image: a new NSImage
    /// makes AppKit lay out and redraw the button.
    func setIcon(_ icon: IconName, label: String) {
        guard icon != iconName || label != iconLabel || drawnGlyph == nil else { return }
        iconName = icon
        iconLabel = label
        applyIcon()
    }

    /// The icon's side instead of the toolbar's or the overlay's (More draws the app's ⋮ at
    /// `OverflowButton.glyphSize`); read on each density change.
    var iconSide: (() -> CGFloat)? { didSet { applyIcon() } }

    /// A toolbar button's glyph, its ink in the middle of the hover box on whole pixels (Lucas 2026-11-18: "the
    /// containers/hover is not centered within the icon"); the cell would center the glyph's image instead.
    private lazy var glyphView: InkCenteredGlyphView = {
        let view = InkCenteredGlyphView(frame: bounds)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        return view
    }()

    /// A view the button draws in place of its glyph, centered (the profile button's avatar): the glyph hides
    /// while it is set, and the button keeps the press, the hover fill, the tooltip and the label.
    var glyphReplacement: NSView? {
        didSet {
            guard glyphReplacement !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let view = glyphReplacement {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
                NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: centerXAnchor), view.centerYAnchor.constraint(equalTo: centerYAnchor)])
            }
            if isToolbar { glyphView.isHidden = glyphReplacement != nil }
        }
    }

    /// The glyph the button draws: the toolbar's in ``glyphView``, an overlay's as the cell's image.
    var drawnGlyph: NSImage? { isToolbar ? glyphView.glyph : image }
    /// The image the button shows, centered in its square: a toolbar button's is the box's size, its ink centered.
    var drawnImage: NSImage? { isToolbar ? glyphView.image : image }

    private func applyIcon() {
        let label = iconLabel
        let side = iconSide?() ?? (isToolbar ? OmnibarStyle.toolbarIconSize : CGFloat.iconRowSize(forLabelPointSize: BrowserMetrics.symbolPointSize))
        let key = IconKey(icon: iconName, size: side)
        if appliedIconKey == key, appliedIconLabel == label, drawnGlyph != nil { return }
        let icon = cachedIcons.entries[key] ?? {
            while cachedIcons.entries.count >= 8, cachedIcons.head < cachedIcons.order.count {
                cachedIcons.entries.removeValue(forKey: cachedIcons.order[cachedIcons.head]); cachedIcons.head += 1
            }
            if cachedIcons.head >= 8 { cachedIcons.order.removeFirst(cachedIcons.head); cachedIcons.head = 0 }
            let resolved = NSImage.icon(iconName, size: side)
            cachedIcons.entries[key] = resolved; cachedIcons.order.append(key)
            return resolved
        }()
        if icon.accessibilityDescription != label { icon.accessibilityDescription = label }
        if isToolbar {
            if image != nil { image = nil }
            if glyphView.glyph !== icon { glyphView.glyph = icon }
            glyphView.contentTintColor = contentTintColor
        } else if image !== icon {
            image = icon
        }
        let nextTip = showsToolTip ? label : nil
        if themedToolTip != nextTip { themedToolTip = nextTip }
        setAccessibilityLabel(label)
        appliedIconKey = key
        appliedIconLabel = label
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            hover?.refresh()
            updateFill()
        }
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { updateFill() } }
    }

    /// A toggle that is on (design mode, open DevTools) keeps the pressed
    /// fill; the app accent is a neutral gray, so a tint would not read.
    var isOn = false {
        didSet { if isOn != oldValue { updateFill() } }
    }

    /// A ring around the icon (`BrowserToolbarButtonState.progress`): 0...1
    /// fills that much of it from the top, clockwise; a negative value (size
    /// unknown) draws a short arc; nil hides it.
    var progress: Double? {
        didSet { if progress != oldValue { updateProgressRing() } }
    }
    private var ringTrack: CAShapeLayer?
    private var ringArc: CAShapeLayer?

    private func updateProgressRing() {
        guard let layer, let progress else {
            if ringTrack?.isHidden == false { ringTrack?.isHidden = true }
            if ringArc?.isHidden == false { ringArc?.isHidden = true }
            return
        }
        let track = ringTrack ?? makeRingLayer(in: layer)
        let arc = ringArc ?? makeRingLayer(in: layer)
        ringTrack = track
        ringArc = arc
        // No implicit animation: the ring follows the bytes in steps (motion: allow, it never animates).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = (cachedRingPath?.bounds == bounds && cachedRingPath?.isFlipped == isFlipped ? cachedRingPath?.path : nil) ?? {
            let rect = bounds.insetBy(dx: 2.5, dy: 2.5), built = CGMutablePath()
            // From 12 o'clock, clockwise on screen: in a flipped view y grows down, so top is -90° and a growing angle turns clockwise.
            let top: CGFloat = isFlipped ? -.pi / 2 : .pi / 2
            built.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) / 2,
                         startAngle: top, endAngle: isFlipped ? top + 2 * .pi : top - 2 * .pi, clockwise: !isFlipped)
            let immutable = built.copy() ?? built
            cachedRingPath = (bounds, isFlipped, immutable)
            return immutable
        }()
        for ring in [track, arc] {
            if ring.frame != layer.bounds { ring.frame = layer.bounds }
            if ring.path !== path { ring.path = path }
            if ring.isHidden { ring.isHidden = false }
        }
        performWithTheme {
            let trackCG = Palette.textPrimary.withAlphaComponent(0.18).cgColor
            let arcCG = Palette.textPrimary.cgColor
            if track.strokeColor != trackCG { track.strokeColor = trackCG }
            if arc.strokeColor != arcCG { arc.strokeColor = arcCG }
        }
        if arc.strokeStart != 0 { arc.strokeStart = 0 }
        let nextEnd: CGFloat = progress < 0 ? 0.2 : CGFloat(max(0.02, min(1, progress)))
        if arc.strokeEnd != nextEnd { arc.strokeEnd = nextEnd }
        CATransaction.commit()
    }

    private func makeRingLayer(in layer: CALayer) -> CAShapeLayer {
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.lineWidth = 2
        ring.lineCap = .round
        ring.actions = ["strokeEnd": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
        layer.addSublayer(ring)
        return ring
    }

    override func layout() {
        super.layout()
        if isToolbar, glyphView.frame != bounds { glyphView.frame = bounds }
        if progress != nil { updateProgressRing() }
    }

    /// Chrome's pressed lock: the button keeps its pressed fill while its menu or bubble is
    /// open. When it closes the hover is read again from the pointer: an `NSMenu` tracks the
    /// mouse itself, so the button got no exit event while it was open (u2426).
    var isMenuOpen = false {
        didSet {
            guard isMenuOpen != oldValue else { return }
            if !isMenuOpen { if pressTracker == nil { holdsPress = false }; hover?.refresh() }
            updateFill()
        }
    }

    // A button hidden under a still pointer (collapsed, its tab parked)
    // gets no exit event: hover follows the pointer and the frame instead.
    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        isEnabled ? NSMenu.withoutSystemItems(menuProvider?() ?? super.menu(for: event)) : nil
    }

    /// A right-click presses a button whose press opens a menu (the toolbar's
    /// profile, theme and More, cx-2lm4): right-click shows the same menu.
    var rightClickPresses = false

    override func otherMouseDown(with event: NSEvent) {
        guard onMiddleClick != nil, event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard let onMiddleClick, event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onMiddleClick(event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard rightClickPresses, isEnabled else { return super.rightMouseDown(with: event) }
        performClick(nil)
    }

    /// A press held for 0.4 s shows the menu under the button instead of
    /// clicking (long-press Back and Forward).
    override func mouseDown(with event: NSEvent) {
        showedHoldMenu = false
        pressTracker = nil
        holdsPress = false
        // Control-click stays a right-click (`menu(for:)`); every other press opens the menu now.
        if opensOnPress, isEnabled, !event.modifierFlags.contains(.control) {
            holdsPress = true
            _ = sendAction(action, to: target)
            return
        }
        if menuProvider != nil, isEnabled {
            holdTimer.schedule(after: .milliseconds(400)) { @MainActor [weak self] in self?.showHoldMenu() }
        }
        super.mouseDown(with: event)
        holdTimer.cancel()
    }

    /// The held press's drags go to the menu it opened (``pressTracker``).
    override func mouseDragged(with event: NSEvent) {
        guard holdsPress else { return super.mouseDragged(with: event) }
        pressTracker?(event)
    }

    /// The held press's release goes to the menu it opened: on a row it runs it, on the button it is a
    /// click and the menu stays open, anywhere else it closes the menu (``GlassMenu/trackPress(_:)``).
    override func mouseUp(with event: NSEvent) {
        guard holdsPress else { return super.mouseUp(with: event) }
        holdsPress = false
        let tracker = pressTracker
        pressTracker = nil
        tracker?(event)
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        guard !showedHoldMenu else { return false }
        return super.sendAction(action, to: target)
    }

    private func showHoldMenu() {
        guard let menu = menuProvider?() else { return }
        showedHoldMenu = true
        // From a run-loop callout, not the timer's main-actor job: a menu tracking inside a main-queue
        // job holds the main queue until it closes, and the click that closes it waits on everything
        // queued meanwhile (Leo, 2026-10-29: "clicking out of a context menu is sometimes slow").
        MainRunLoopBlock.perform { [weak self] in
            guard let self, window != nil else { return }
            isMenuOpen = true
            menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: self, gap: PopupPlacement.defaultGap), in: self)
            isMenuOpen = false
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
        updateFill()
    }

    func updateFill(animated: Bool = false) {
        let newTab = isToolbar && isInNewTabRow
        let nextAlpha = isEnabled ? 1 : (isToolbar ? OmnibarStyle.toolbarDisabledIconAlpha(for: self, isNewTab: newTab, isReload: iconName == .browserToolbarReload) : 0.35)
        performWithTheme {
            let color: NSColor = if !isEnabled {
                .clear
            } else if isHighlighted || isOn || isMenuOpen {
                Palette.selectionFill
            } else if isHovering, DesignSettings.shared.showsHoverFills {
                Palette.hoverFill
            } else {
                .clear
            }
            let active = isHovering || isHighlighted || isOn || isMenuOpen
            let tint = isToolbar ? (active ? Palette.textPrimary : OmnibarStyle.toolbarIconRestTint(for: self, isNewTab: newTab)) : Palette.textSecondary
            let fillCG = color.cgColor
            let nextState = FillPaintState(alpha: nextAlpha, fillColor: fillCG, tintColor: tint.cgColor)
            let fillMatches = fillCG.alpha == 0 ? ((layer?.backgroundColor?.alpha ?? 0) == 0) : (layer?.backgroundColor == fillCG)
            if !animated, layer?.animation(forKey: "backgroundColor") == nil, appliedFillState == nextState,
               alphaValue == nextAlpha, fillMatches, !isToolbar || glyphView.contentTintColor != nil { return }
            if alphaValue != nextAlpha { alphaValue = nextAlpha }
            if let layer { ChromeHover.paint(layer, color, animated: animated && window != nil, pressed: isHighlighted) }
            contentTintColor = tint
            if isToolbar { glyphView.contentTintColor = tint }
            appliedFillState = nextState
        }
        if progress != nil { updateProgressRing() }
    }
}
