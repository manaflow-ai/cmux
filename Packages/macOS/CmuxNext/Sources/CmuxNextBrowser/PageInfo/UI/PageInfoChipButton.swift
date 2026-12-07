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
            icon.contentTintColor = indicator.tone == .danger ? tint : (newTabSearch ? OmnibarStyle.newTabMutedInk : OmnibarStyle.iconInk)
            text.textColor = tint
        }
    }

    private func apply() {
        icon.image = NSImage.icon(symbol: indicator.symbol, size: OmnibarStyle.iconSide)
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
        icon.frame = NSRect(x: (side - iconSize.width) / 2 + inkSkew, y: (side - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
        // The label's frame holds its text and its 2 pt padding on each side
        // (`naturalSize`); `intrinsicContentSize` is the text alone, and a
        // frame that narrow cut the last glyph ("File" lost its "e" edge).
        // The text itself still starts `side` points in.
        let size = text.naturalSize
        text.frame = NSRect(x: side - 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// How much further the glyph's ink starts from its box's top than from its box's left, in points: the chip moves its
    /// icon that far right, so what the eye sees sits as far from the bar's side as from its top (Lawrence 2026-12-06:
    /// "top and left padding must be identical"; the box already is, `OmnibarStyle.iconInset(icon:)`). A glyph's ink is
    /// not square in its box: the tune icon's starts half a point lower than it starts in. The across move keeps the
    /// glyph on the rows a tab's icon takes (``OmnibarStyle/chipCenterShift``). Measured once per image and scale.
    private var inkSkew: CGFloat {
        guard let image = icon.image else { return 0 }
        let scale = window?.backingScaleFactor ?? 2
        if let skew = measuredSkew, skew.image === image, skew.scale == scale { return skew.value }
        let value = Self.inkSkew(image, scale: scale)
        measuredSkew = (image, scale, value)
        return value
    }
    private var measuredSkew: (image: NSImage, scale: CGFloat, value: CGFloat)?

    /// `image`'s first lit row less its first lit column (top-left origin), counting each pixel of `scale` past 2% alpha,
    /// as a 2x capture of the bar counts the ink (`OmnibarIconCornerTests`); 0 when it draws nothing.
    static func inkSkew(_ image: NSImage, scale: CGFloat) -> CGFloat {
        let width = Int((image.size.width * scale).rounded()), height = Int((image.size.height * scale).rounded())
        guard width > 0, height > 0, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return 0 }
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        // The rep's rows run top to bottom.
        var top: Int?, left: Int?
        for y in 0..<height {
            for x in 0..<width where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                if top == nil { top = y }
                left = min(left ?? x, x)
            }
        }
        guard let top, let left else { return 0 }
        return CGFloat(top - left) / scale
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
        needsLayout = true
    }

    /// The ink is measured at the window's scale (``inkSkew``).
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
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
