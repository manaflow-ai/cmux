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
        return ceil(side + text.intrinsicContentSize.width + padding)
    }

    /// While input is in progress, the highlighted page suggestion's site, whose icon the chip draws in place of its
    /// globe once known (Leo 2026-12-16: "yo the omnibar favicon isn't fixed yet!"); its read and the icon.
    private var site: URL?
    private(set) var siteTask: Task<Void, Never>?
    private(set) var siteIcon: NSImage?

    private let icon = NSImageView()
    private let text = ChromeLabel(labelWithString: "")
    private let density = DensityBinding()
    /// Where the pointer is now (`OmnibarPointer`); no hover while the chip
    /// opens nothing.
    private var hover: PointerHover?
    private var isHovering: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovering }
    private var isPressed = false { didSet { refreshFill() } }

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

    private var labelText: String? {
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
            icon.contentTintColor = indicator.tone == .danger ? tint : (newTabSearch ? OmnibarStyle.newTabMutedInk : OmnibarStyle.inBarIconInk(for: self))
            text.textColor = tint
        }
    }

    /// Shows the bar's state `shown` for the page at `site`: its indicator, and while input is in progress the
    /// highlighted page row's site icon in place of the globe, asked as that row asks.
    func show(_ shown: OmnibarPresentation, site: PageInfoSite, source: ((_ url: URL, _ fetching: Bool) async -> NSImage?)?) {
        indicator = PageInfoIndicator.resolve(site: site, chip: shown.chip)
        showSite(shown.chipRow.flatMap(SuggestionRowView.siteIconRequest), source: source)
    }

    /// Draws `request`'s site icon (``SuggestionRowView/siteIconRequest(_:)``, read through `source`, the rows' own
    /// `AddressBarView.rowFavicon`) once it is known; nil or no icon: the indicator's glyph.
    func showSite(_ request: (url: URL, fetching: Bool)?, source: ((_ url: URL, _ fetching: Bool) async -> NSImage?)?) {
        guard request?.url != site else { return }
        site = request?.url
        siteTask?.cancel()
        siteTask = nil
        if siteIcon != nil {
            siteIcon = nil
            apply()
        }
        guard let request, let source else { return }
        // task-owner: this chip; cancelled when the chip stands for another site or none.
        siteTask = Task { [weak self] in
            let image = await source(request.url, request.fetching)
            guard !Task.isCancelled, let self, self.site == request.url, let image else { return }
            self.siteIcon = image
            self.apply()
        }
    }

    private func apply() {
        let side = OmnibarStyle.iconSide
        icon.image = siteIcon.map { image in
            let sized = image.copy() as? NSImage ?? image
            sized.size = NSSize(width: side, height: side)
            return sized
        } ?? NSImage.icon(symbol: indicator.symbol, size: side)
        applyTint()
        text.font = OmnibarStyle.font
        text.stringValue = labelText ?? ""
        text.isHidden = labelText == nil || collapsesLabel
        themedToolTip = indicator.isTriggerable ? [PageInfoStrings.viewSiteInformation, collapsesLabel ? labelText : nil]
            .compactMap(\.self).joined(separator: ", ") : nil
        setAccessibilityLabel([PageInfoStrings.viewSiteInformation, labelText].compactMap(\.self).joined(separator: ", "))
        setAccessibilityEnabled(indicator.isTriggerable)
        hover?.refresh()
        if !indicator.isTriggerable { isPressed = false }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let side = OmnibarStyle.chipSize
        guard !text.isHidden else { return NSSize(width: side, height: side) }
        return NSSize(width: labeledWidth, height: side)
    }

    override func layout() {
        super.layout()
        // The bar's height can change live (density, `browser.omnibar.height`): the corner follows it.
        layer?.cornerRadius = Metrics.buttonCornerRadius(proportionalTo: min(bounds.width, bounds.height))
        let side = bounds.height
        let iconSize = icon.intrinsicContentSize
        icon.frame = NSRect(x: (side - iconSize.width) / 2, y: (side - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
        // The label's frame holds its text and its 2 pt padding on each side
        // (`naturalSize`); `intrinsicContentSize` is the text alone, and a
        // frame that narrow cut the last glyph ("File" lost its "e" edge).
        // The text itself still starts `side` points in.
        let size = text.naturalSize
        text.frame = NSRect(x: side - 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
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
        guard indicator.isTriggerable else { return }
        isPressed = true
        pressLocation = event.locationInWindow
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
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 || event.keyCode == 76 {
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

    private var showsFocus = false { didSet { refreshFill() } }

    /// The hover fill eases in and clears at once; a press shows at once (`ChromeHover.fade`).
    private func refreshFill(animated: Bool = false) {
        layer?.borderWidth = Metrics.lineWidth(showsFocus ? 1.5 : 0)
        guard let layer else { return }
        performWithTheme {
            let fill: NSColor? = isPressed ? PageInfoStyle.pressed : (isHovering ? OmnibarStyle.chipHoverFill : nil)
            ChromeHover.paint(layer, fill, animated: animated && window != nil, pressed: isPressed)
            layer.borderColor = PageInfoStyle.focusRing.cgColor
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
