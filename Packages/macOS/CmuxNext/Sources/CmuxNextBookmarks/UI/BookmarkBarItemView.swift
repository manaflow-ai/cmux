import AppKit
import CmuxNextDesign

/// One bookmark or folder on the bar: icon and title, a gray hover fill,
/// no accent color. Clicks and drags are reported to the bar.
final class BookmarkBarItemView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let iconSize: CGFloat
        let space4: CGFloat
        let space2: CGFloat
        let cornerRadius: CGFloat
        let font: NSFont
        let isEmpty: Bool
    }

    private struct ThemeKey: Equatable {
        let textPrimary: ColorKey
        let textSecondary: ColorKey
    }

    let node: BookmarkNode
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private var hovered = false
    private var pressed = false
    /// Only a hover change fades the fill (`ChromeHover.fade`); redraws for
    /// any other reason paint at once.
    private var fadesNextFill = false
    private var tracking: NSTrackingArea?
    var onClick: ((BookmarkBarItemView, NSEvent) -> Void)?
    var onDragStart: ((BookmarkBarItemView, NSEvent) -> Void)?
    var onContextMenu: ((BookmarkBarItemView) -> NSMenu?)?
    private var downEvent: NSEvent?
    struct TitleMetricsKey: Equatable {
        let font: NSFont
        let scale: CGFloat
    }

    private var cachedTitleWidth: (key: TitleMetricsKey, width: CGFloat)?
    private(set) var cachedTitleHeight: (key: TitleMetricsKey, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    var layoutApplyCount = 0
    var themeApplyCount = 0
    var measureTitleWidth: @MainActor (String, NSFont) -> CGFloat = { title, font in
        ceil((title as NSString).size(withAttributes: [.font: font]).width)
    }
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { label in
        ceil(label.intrinsicContentSize.height)
    }

    static var maxWidth: CGFloat { Metrics.tabMaxWidth * 0.8 }

    init(node: BookmarkNode, image: NSImage?) {
        self.node = node
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        icon.image = image
        icon.imageScaling = .scaleProportionallyDown
        label.stringValue = node.displayTitle
        label.lineBreakMode = .byTruncatingTail
        label.truncatesLastVisibleLine = true
        addSubview(icon)
        addSubview(label)
        applyTheme()
        // A bookmark that shows its title has no tooltip (a1315's cut 2); one drawn as its icon alone is named by it.
        themedToolTip = node.displayTitle.isEmpty ? node.url?.absoluteString : nil
        setAccessibilityHelp(node.url?.absoluteString)
        setAccessibilityElement(true)
        setAccessibilityRole(node.isFolder ? .menuButton : .button)
        setAccessibilityLabel(node.displayTitle)
        setAccessibilityIdentifier("cmux.bookmarks.bar.item")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Width the item wants: padding, icon, gap, title, capped.
    var preferredWidth: CGFloat {
        let iconSize = Metrics.smallIconSize
        let text = measuredTitleWidth()
        // NSTextField draws its text with a small inset on each side.
        let gap = text > 0 ? Metrics.space2 + Metrics.space2 : 0
        return min(Metrics.space4 * 2 + iconSize + gap + text, Self.maxWidth)
    }

    private func measuredTitleWidth() -> CGFloat {
        guard !node.displayTitle.isEmpty else { return 0 }
        let font = Typography.body
        let key = TitleMetricsKey(font: font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTitleWidth, cached.key == key { return cached.width }
        let width = measureTitleWidth(node.displayTitle, font)
        cachedTitleWidth = (key, width)
        return width
    }

    private func currentTitleHeight(font: NSFont) -> CGFloat {
        let key = TitleMetricsKey(font: font, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedTitleHeight, cached.key == key { return cached.height }
        let height = measureLabelHeight(label)
        cachedTitleHeight = (key, height)
        return height
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedTitleWidth = nil
        cachedTitleHeight = nil
        appliedLayoutKey = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let iconSize = Metrics.smallIconSize
        let space4 = Metrics.space4
        let space2 = Metrics.space2
        let cornerRadius = Metrics.itemCornerRadius
        let font = Typography.body
        let isEmpty = node.displayTitle.isEmpty
        let key = LayoutKey(
            bounds: bounds,
            iconSize: iconSize,
            space4: space4,
            space2: space2,
            cornerRadius: cornerRadius,
            font: font,
            isEmpty: isEmpty
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        if layer?.cornerRadius != cornerRadius { layer?.cornerRadius = cornerRadius }
        let iconFrame = NSRect(x: space4, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        if icon.frame != iconFrame { icon.frame = iconFrame }
        if label.font != font { label.font = font }
        if label.isHidden != isEmpty { label.isHidden = isEmpty }
        guard !isEmpty else { return }
        let labelX = iconFrame.maxX + space2
        let height = currentTitleHeight(font: font)
        let labelFrame = NSRect(x: labelX, y: (bounds.height - height) / 2, width: max(0, bounds.width - labelX - space4), height: height)
        if label.frame != labelFrame { label.frame = labelFrame }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ value: Bool) {
        guard hovered != value else { return }
        hovered = value
        fadesNextFill = true
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        downEvent = event
        pressed = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = downEvent else { return }
        let distance = hypot(event.locationInWindow.x - down.locationInWindow.x, event.locationInWindow.y - down.locationInWindow.y)
        guard distance > 4 else { return }
        downEvent = nil
        pressed = false
        needsDisplay = true
        onDragStart?(self, down)
    }

    override func mouseUp(with event: NSEvent) {
        pressed = false
        needsDisplay = true
        guard downEvent != nil else { return }
        downEvent = nil
        onClick?(self, event)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        onClick?(self, event)
    }

    override func menu(for event: NSEvent) -> NSMenu? { NSMenu.withoutSystemItems(onContextMenu?(self)) }

    override func accessibilityPerformPress() -> Bool {
        guard let event = NSApp.currentEvent else { return false }
        onClick?(self, event)
        return true
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    private func applyTheme() {
        performWithTheme {
            let textPrimary = Palette.textPrimary
            let textSecondary = Palette.textSecondary
            let key = ThemeKey(textPrimary: ColorKey(textPrimary), textSecondary: ColorKey(textSecondary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            themeApplyCount += 1
            label.textColor = textPrimary
            icon.contentTintColor = textSecondary
        }
    }

    override func updateLayer() {
        performWithTheme {
            let fill = pressed ? Palette.pressedFill : (hovered ? Palette.hoverFill : NSColor.clear)
            if let layer { ChromeHover.paint(layer, fill, animated: fadesNextFill && window != nil, pressed: pressed) }
        }
        fadesNextFill = false
    }
}
