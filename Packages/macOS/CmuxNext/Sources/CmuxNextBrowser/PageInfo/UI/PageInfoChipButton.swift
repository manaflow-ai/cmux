import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The omnibar's leading page-info button (the location icon): the
/// tune icon for secure pages, a "Not secure" / "Dangerous" chip with text,
/// or an input icon while the user types. Transparent at rest with a 6 pt
/// hover shape. Opens page info on click, Space or Return.
final class PageInfoChipButton: NSView, PointerHoverReporting {
    var onPress: (() -> Void)?

    var indicator = PageInfoIndicator(symbol: PageInfoIndicator.searchSymbol, isTriggerable: false) {
        didSet { if oldValue != indicator { apply() } }
    }

    /// The bar has no room for the label (a narrow pane, ``OmnibarNarrowFit``): the chip shows its icon alone, as
    /// Chrome's location icon drops its "Not secure" text, and the label stays in its accessibility label and tooltip.
    var collapsesLabel = false {
        didSet { if oldValue != collapsesLabel { apply() } }
    }

    /// The chip's width with its label shown (its icon's width when it has no label), whether or not it is collapsed.
    var labeledWidth: CGFloat {
        let side = OmnibarStyle.chipSize
        guard labelText != nil else { return side }
        let padding = (side - OmnibarStyle.iconPointSize) / 2
        return ceil(side + currentTextMetrics().intrinsicWidth + padding)
    }

    /// Site icon previewed for the highlighted suggestion row while input is in progress
    /// (Leo 2026-12-18: "preview the favicons !!!"). Shown in place of the input globe only.
    var previewFavicon: NSImage? {
        didSet { if oldValue !== previewFavicon { applyIcon() } }
    }

    private var displayedFavicon: NSImage? {
        !indicator.isTriggerable && indicator.symbol == "globe" ? previewFavicon : nil
    }

    struct TextMetricsKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    struct TextMetrics: Equatable {
        let naturalSize: NSSize
        let intrinsicWidth: CGFloat
    }

    private struct SymbolKey: Hashable { let symbol: String, side: CGFloat }
    private static let symbolCacheLimit = 16
    private let icon = NSImageView()
    private let text = ChromeLabel(labelWithString: "")
    private let density = DensityBinding()
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    private(set) var cachedTextMetrics: (key: TextMetricsKey, metrics: TextMetrics)?
    var resolveSymbol: @MainActor (String, CGFloat) -> NSImage = { NSImage.icon(symbol: $0, size: $1) }
    /// Where the pointer is now (`OmnibarPointer`); no hover while the chip
    /// opens nothing.
    private var hover: PointerHover?
    private var isHovering: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovering }
    struct TintState: Equatable {
        let iconTint: CGColor?
        let textTint: CGColor
    }
    struct FillState: Equatable {
        let borderWidth: CGFloat
        let borderColor: CGColor
        let fillColor: CGColor?
        let pressed: Bool
    }
    struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let cornerRadius: CGFloat
        let iconSide: CGFloat
        let textHidden: Bool
        let textSize: NSSize
    }
    private var isPressed = false { didSet { if isPressed != oldValue { refreshFill() } } }
    private(set) var appliedTintState: TintState?
    private(set) var appliedFillState: FillState?
    private(set) var cachedLayoutKey: LayoutKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        focusRingType = .none
        layer?.cornerRadius = OmnibarStyle.chipButtonCornerRadius
        layer?.cornerCurve = .continuous
        icon.imageScaling = .scaleNone
        text.isHidden = true
        text.lineBreakMode = .byClipping
        addSubview(icon)
        addSubview(text)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        density.update { [weak self] in self?.apply() }
        density.start()
        hover = PointerHover(self) { [weak self] _ in self?.refreshFill(animated: true) }
        hover?.isHoverable = { [weak self] in self?.indicator.isTriggerable ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The text beside the icon, as drawn (nil: the icon alone).
    var labelText: String? {
        switch indicator.label {
        case .notSecure: PageInfoStrings.notSecure
        case .dangerous: PageInfoStrings.dangerous
        case .file: PageInfoStrings.file
        case .keyword(let name): name
        case nil: nil
        }
    }

    /// Re-reads the bar's ink (a look change: glass, transparency; `AddressBarView.repaintInk`).
    func repaintInk() { applyTint() }

    private func applyTint() {
        performWithTheme {
            let tint = indicator.tone == .danger ? PageInfoStyle.danger : OmnibarStyle.textPrimary
            let newTabSearch = isInNewTabRow && !indicator.isTriggerable && indicator.label == nil
            let iconTint = indicator.tone == .danger ? tint : (newTabSearch ? OmnibarStyle.newTabMutedInk : OmnibarStyle.inBarIconInk(for: self))
            let resolvedIconTint = displayedFavicon == nil ? iconTint : nil
            let state = TintState(iconTint: resolvedIconTint?.cgColor, textTint: tint.cgColor)
            guard appliedTintState != state else { return }
            appliedTintState = state
            if icon.contentTintColor != resolvedIconTint { icon.contentTintColor = resolvedIconTint }
            if text.textColor != tint { text.textColor = tint }
        }
    }

    private func cachedSymbol(_ symbol: String, side: CGFloat) -> NSImage {
        let key = SymbolKey(symbol: symbol, side: side)
        if let cached = cachedSymbols[key] { return cached }
        let image = resolveSymbol(symbol, side)
        if cachedSymbols.count >= Self.symbolCacheLimit { cachedSymbols.removeAll(keepingCapacity: true) }
        cachedSymbols[key] = image
        return image
    }

    private func applyIcon() {
        let side = OmnibarStyle.iconSide
        let nextImage = displayedFavicon.map { image in
            if image.size == NSSize(width: side, height: side) { return image }
            let sized = image.copy() as? NSImage ?? image
            sized.size = NSSize(width: side, height: side)
            return sized
        } ?? cachedSymbol(indicator.symbol, side: side)
        if icon.image !== nextImage { icon.image = nextImage }
        applyTint()
    }

    private func currentTextMetrics() -> TextMetrics {
        let key = TextMetricsKey(text: text.stringValue, font: text.font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTextMetrics, cached.key == key { return cached.metrics }
        let metrics = TextMetrics(naturalSize: text.naturalSize, intrinsicWidth: text.intrinsicContentSize.width)
        cachedTextMetrics = (key, metrics)
        return metrics
    }

    private func apply() {
        applyIcon()
        let font = OmnibarStyle.font
        if text.font != font { text.font = font }
        let currentLabel = labelText
        let nextText = currentLabel ?? ""
        if text.stringValue != nextText { text.stringValue = nextText }
        let hideText = currentLabel == nil || collapsesLabel
        if text.isHidden != hideText { text.isHidden = hideText }
        let baseInfo = PageInfoStrings.viewSiteInformation
        let nextTip: String? = if indicator.isTriggerable {
            if collapsesLabel, let currentLabel { "\(baseInfo), \(currentLabel)" } else { baseInfo }
        } else {
            nil
        }
        if themedToolTip != nextTip { themedToolTip = nextTip }
        let a11yLabel = currentLabel.map { "\(baseInfo), \($0)" } ?? baseInfo
        if accessibilityLabel() != a11yLabel { setAccessibilityLabel(a11yLabel) }
        setAccessibilityEnabled(indicator.isTriggerable)
        hover?.refresh()
        if !indicator.isTriggerable { isPressed = false }
        cachedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let side = OmnibarStyle.chipSize
        guard !text.isHidden else { return NSSize(width: side, height: side) }
        return NSSize(width: labeledWidth, height: side)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedTextMetrics = nil
        cachedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The bar's height can change live (density, `browser.omnibar.height`): the corner follows it.
        let radius = Metrics.buttonCornerRadius(proportionalTo: min(bounds.width, bounds.height))
        let iconSide = OmnibarStyle.iconSide
        let textHidden = text.isHidden
        let textSize = textHidden ? .zero : currentTextMetrics().naturalSize
        let key = LayoutKey(boundsSize: bounds.size, cornerRadius: radius, iconSide: iconSide, textHidden: textHidden, textSize: textSize)
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        let side = bounds.height
        let iconFrame = NSRect(x: (side - iconSide) / 2, y: (bounds.height - iconSide) / 2, width: iconSide, height: iconSide)
        if icon.frame != iconFrame { icon.frame = iconFrame }
        guard !textHidden else { return }
        // The label's frame holds its text and its 2 pt padding on each side
        // (`naturalSize`); `intrinsicContentSize` is the text alone, and a
        // frame that narrow cut the last glyph ("File" lost its "e" edge).
        // The text itself still starts `side` points in.
        let textFrame = NSRect(x: side - 2, y: (bounds.height - textSize.height) / 2, width: textSize.width, height: textSize.height)
        if text.frame != textFrame { text.frame = textFrame }
    }

    // MARK: Mouse and keyboard

    override func hitTest(_ point: NSPoint) -> NSView? {
        indicator.isTriggerable ? super.hitTest(point) : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
        // A theme change while the chrome was out of the window (a tab moved to another pane or
        // window, an agent driving it off screen) is no appearance change on return when it keeps
        // light or dark: take this scope's ink now (https://github.com/manaflow-ai/cmux/issues/42436).
        if window != nil {
            refreshFill()
            applyTint()
        }
    }

    /// The page a drag that starts on the chip carries; nil: no drag.
    var dragItem: (() -> BrowserURLDragItem?)?
    /// Where the press began, in window points, until it drags or ends.
    private var pressLocation: NSPoint?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        guard indicator.isTriggerable else { return }
        isPressed = true
        pressLocation = event.locationInWindow
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isPressed = false
            pressLocation = nil
        }
    }

    /// Chrome: dragging the location icon drags the page out as a link.
    override func mouseDragged(with event: NSEvent) {
        guard isPressed, let start = pressLocation, let item = dragItem?() else { return }
        let moved = hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y)
        guard moved >= 3 else { return }
        isPressed = false
        pressLocation = nil
        let dragging = NSDraggingItem(pasteboardWriter: item.pasteboardItem)
        let label = NSAttributedString(string: item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.absoluteString,
                                       attributes: [.font: OmnibarStyle.font, .foregroundColor: NSColor.labelColor])
        let size = NSSize(width: min(ceil(label.size().width) + 8, 360), height: ceil(label.size().height) + 4)
        let image = NSImage(size: size, flipped: false) { rect in
            label.draw(with: rect.insetBy(dx: 4, dy: 2), options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin])
            return true
        }
        let origin = convert(event.locationInWindow, from: nil)
        dragging.setDraggingFrame(NSRect(origin: NSPoint(x: origin.x - 8, y: origin.y - size.height / 2), size: size), contents: image)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    /// Page info opens on release inside the button.
    override func mouseUp(with event: NSEvent) {
        pressLocation = nil
        guard isPressed else { return }
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    /// Focusable with Full Keyboard Access, like other toolbar buttons.
    override var acceptsFirstResponder: Bool { indicator.isTriggerable && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, event.charactersIgnoringModifiers == " " || event.keyCode == 36 || event.keyCode == 76 {
            onPress?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard indicator.isTriggerable else { return false }
        onPress?()
        return true
    }

    // Gray keyboard focus instead of the accent-colored system ring.
    override func becomeFirstResponder() -> Bool {
        showsFocus = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        showsFocus = false
        return super.resignFirstResponder()
    }

    private var showsFocus = false { didSet { if showsFocus != oldValue { refreshFill() } } }

    /// The hover fill eases in and clears at once; a press shows at once (`ChromeHover.fade`).
    private func refreshFill(animated: Bool = false) {
        guard let layer else { return }
        let borderWidth = Metrics.lineWidth(showsFocus ? 1.5 : 0)
        performWithTheme {
            let fill: NSColor? = isPressed ? PageInfoStyle.pressed : (isHovering ? OmnibarStyle.chipHoverFill : nil)
            let borderColor = PageInfoStyle.focusRing.cgColor
            let state = FillState(borderWidth: borderWidth, borderColor: borderColor, fillColor: fill?.cgColor, pressed: isPressed)
            guard appliedFillState != state else { return }
            appliedFillState = state
            if layer.borderWidth != borderWidth { layer.borderWidth = borderWidth }
            ChromeHover.paint(layer, fill, animated: animated && window != nil, pressed: isPressed)
            if layer.borderColor != borderColor { layer.borderColor = borderColor }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
        applyTint()
    }
}

extension PageInfoChipButton: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link]
    }
}
