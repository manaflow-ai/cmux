public import AppKit
import CmuxNextDesignTokens

/// A toast's action (Undo, Reopen, Details), Don't Show Again or close button: a clear text button
/// in the primary text color (Don't Show Again in the secondary one, lit under the pointer: it is the
/// quiet choice), or a small xmark, on the toast's own surface,
/// with the shared hover fill only under the pointer. No second capsule, no
/// accent color.
@MainActor
public final class CmuxToastButton: ClickableButton {
    public enum Style {
        case action
        /// Don't Show Again: a text button in the secondary text color, regular weight.
        case quiet
        case close
        /// A primary action filled with the theme's accent (``CmuxToastStyle/filledAction``).
        case filled
        /// A primary action filled with the toast's own ink, the title in the glass's color: a small
        /// dark Undo on light glass, a light one on dark (``CmuxToastStyle/v2``).
        case ink
    }

    /// Whether the button is the accent-filled primary action.
    public var isFilled: Bool { style == .filled }

    /// Horizontal padding of the action title inside its hover fill.
    static let titlePadding: CGFloat = 6
    /// Every toast button's height, and close's side: one height, so each sits the toast's padding from its top
    /// and bottom and close the same padding from its trailing edge (``CmuxToastView/geometry``).
    public static let height: CGFloat = 22
    /// The hover and pressed shape's corner: the toast's concentric child corner
    /// (``ConcentricContainer/childRadius``), at most half the button's height. The toast sets it.
    public var concentricRadius: CGFloat = Metrics.buttonCornerRadius {
        didSet { if concentricRadius != oldValue { needsLayout = true; applyStyle() } }
    }
    /// ``concentricRadius`` on this button's size now.
    private var fittedRadius: CGFloat {
        let side = min(bounds.width, bounds.height)
        return side > 0 ? min(concentricRadius, side / 2) : concentricRadius
    }
    let style: Style
    private var plainTitle: String
    /// A disclosure that is open (a toast's Details while they show): a quiet text link, the
    /// title in the secondary text color with an up chevron after it, never a filled chip. Only
    /// the pointer lights it, like any toast button (Leo, 2026-11-01: "the details toast doesnt
    /// look very good").
    public var isOn = false {
        didSet {
            guard isOn != oldValue, style == .action else { return }
            image = isOn ? Self.disclosureChevron : nil
            imagePosition = isOn ? .imageTrailing : .noImage
            applyStyle()
            invalidateIntrinsicContentSize()
        }
    }
    /// The open disclosure's chevron: the close button's size and weight, so the two read as a pair.
    private struct TitleKey: Equatable {
        let title: String, font: NSFont, red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat
    }
    static let disclosureChevron = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
    private static let closeSymbol = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
    struct IntrinsicWidthKey: Equatable {
        let title: String
        let font: NSFont?
        let chevronWidth: CGFloat
        let style: Style
    }
    struct StyleLayerState: Equatable {
        let writesBackground: Bool
        let cornerRadius: CGFloat?
        let backgroundColor: CGColor?
        let tintColor: CGColor
    }
    struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let radius: CGFloat
        let restsOnFill: Bool
    }
    private var renderedTitleKey: TitleKey?
    private(set) var cachedIntrinsicWidth: (key: IntrinsicWidthKey, width: CGFloat)?
    private(set) var appliedLayerStyle: StyleLayerState?
    private(set) var cachedLayoutKey: LayoutKey?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { title, font, color in
        NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
    }
    /// Room between an open disclosure's title and its chevron: the layout grid's one chevron token
    /// (docs/cmux-next/ui-guidelines.md; Leo, 2026-11-27: "these chevrons are too close dont we have any guidelines
    /// for these yet?").
    static let chevronGap: CGFloat = LayoutGrid.chevronGap
    /// A quiet button that rests on a faint fill of the toast's text color, so it reads as a button and not as
    /// more of the message (``CmuxToastButtonRow/chips``); the pointer still lights it with the hover fill.
    public var restsOnFill = false {
        didSet {
            guard restsOnFill != oldValue else { return }
            if !restsOnFill { hover.refresh(animated: false) }  // back to the hover's own fill (none at rest)
            applyStyle()
        }
    }
    /// The fill the button shows now (tests): nil when it shows none.
    var shownFill: NSColor? { ChromeHover.fillColor(hover.state) }
    private lazy var hover = ChromeHover(self, cornerRadius: Metrics.buttonCornerRadius, behindContent: true)

    public init(style: Style, title: String, target: AnyObject?, action: Selector?) {
        self.style = style
        plainTitle = title
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        self.target = target
        self.action = action
        setAccessibilityLabel(title)
        switch style {
        case .action, .quiet, .filled, .ink:
            heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        case .close:
            image = Self.closeSymbol
            imagePosition = .imageOnly
            widthAnchor.constraint(equalToConstant: Self.height).isActive = true
            heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        hover.refresh(animated: false)
        // Hover follows the pointer and the toast's slot (cx-3wu5).
        hover.followPointer(onChange: { [weak self] in self?.applyStyle() })
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var intrinsicContentSize: NSSize {
        guard style != .close else { return NSSize(width: Self.height, height: Self.height) }
        let chevron = image.map { ceil($0.size.width) + Self.chevronGap } ?? 0
        let key = IntrinsicWidthKey(title: plainTitle, font: renderedTitleKey?.font ?? font, chevronWidth: chevron, style: style)
        if let cached = cachedIntrinsicWidth, cached.key == key {
            return NSSize(width: cached.width, height: Self.height)
        }
        let text = attributedTitle.size()
        // Never narrower than the cell needs to draw the whole title: the cell's own insets clipped a title sized
        // to its text alone to "Restart cmux-tui…" (Leo, 2026-11-03).
        let drawn = cell.map { ceil($0.cellSize.width) } ?? 0
        let width = max(ceil(text.width) + chevron + Self.titlePadding * (style == .filled || style == .ink ? 3 : 2), drawn)
        cachedIntrinsicWidth = (key, width)
        return NSSize(width: width, height: Self.height)
    }

    /// The frame is the alignment rect: the toast's row centres the frames, so Details and close sit on one
    /// centre line. AppKit's own insets for a borderless button put them a
    /// point apart.
    nonisolated public override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func applyStyle() {
        let radius = fittedRadius
        performWithTheme {
            let tint: NSColor
            var writesBackground = false
            var bgRadius: CGFloat?
            var bgColor: CGColor?
            switch style {
            case .action:
                // Open, it is a quiet link (secondary text, lit to primary under the pointer).
                tint = Palette.toastText(!isOn || hover.state.hovering || hover.state.pressed ? .primary : .secondary)
                setStyledTitle(Typography.cardTitle, color: tint)
            case .quiet:
                tint = Palette.toastText(hover.state.hovering || hover.state.pressed ? .primary : .secondary)
                setStyledTitle(Typography.cardMessage, color: tint)
                // The hover fill lives in this layer's background (ChromeHover behindContent): the resting fill
                // goes there only while the pointer is off, and nothing here clears the hover's own fill.
                if restsOnFill, !hover.state.hovering, !hover.state.pressed {
                    writesBackground = true
                    bgRadius = radius
                    bgColor = Palette.toastText(.primary).withAlphaComponent(0.08).cgColor
                }
            case .close:
                tint = Palette.toastText(hover.state.hovering || hover.state.pressed ? .primary : .secondary)
            case .filled:
                // The accent fill, a little deeper under the pointer and pressed; the title on it in the
                // theme's on-accent ink.
                writesBackground = true
                bgRadius = radius
                let fill = Palette.accentFill
                let lit = hover.state.pressed ? fill.blended(withFraction: 0.2, of: .black) : hover.state.hovering ? fill.blended(withFraction: 0.1, of: .black) : fill
                bgColor = (lit ?? fill).cgColor
                tint = Palette.onAccent
                setStyledTitle(Typography.cardTitle, color: tint)
            case .ink:
                // The toast's primary text color as the fill, a little lighter under the pointer and pressed (the
                // fill is the only thing a held button changes); the title in the inverse ink.
                writesBackground = true
                bgRadius = radius
                let fill = Palette.toastText(.primary)
                let lit = hover.state.pressed ? fill.withAlphaComponent(0.72) : hover.state.hovering ? fill.withAlphaComponent(0.86) : fill
                bgColor = lit.cgColor
                tint = Palette.toastInkTitle()
                setStyledTitle(Typography.bodyEmphasized, color: tint)
            }
            let state = StyleLayerState(writesBackground: writesBackground, cornerRadius: bgRadius, backgroundColor: bgColor, tintColor: tint.cgColor)
            let layerMatches = !writesBackground
                || (wantsLayer && layer?.backgroundColor == bgColor && (bgRadius == nil || layer?.cornerRadius == bgRadius))
            guard appliedLayerStyle != state || !layerMatches else { return }
            appliedLayerStyle = state
            if writesBackground {
                if !wantsLayer { wantsLayer = true }
                if let bgRadius, layer?.cornerRadius != bgRadius { layer?.cornerRadius = bgRadius }
                if layer?.backgroundColor != bgColor { layer?.backgroundColor = bgColor }
            }
            if contentTintColor != tint { contentTintColor = tint }
        }
    }

    private func setStyledTitle(_ font: NSFont, color: NSColor) {
        var resolved: NSColor?
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
        let key = resolved.map {
            TitleKey(title: plainTitle, font: font, red: $0.redComponent, green: $0.greenComponent,
                     blue: $0.blueComponent, alpha: $0.alphaComponent)
        }
        if let key, renderedTitleKey == key, attributedTitle.length == plainTitle.utf16.count { return }
        let sizeChanged = renderedTitleKey?.title != plainTitle || renderedTitleKey?.font != font
        attributedTitle = makeAttributedTitle(plainTitle, font, color)
        renderedTitleKey = key
        if sizeChanged { cachedIntrinsicWidth = nil }
    }

    /// Shows `title` (Details while off, Hide Details while on): VoiceOver reads it and the button
    /// sizes to it.
    func setTitle(_ title: String) {
        guard style == .action || style == .filled || style == .ink, title != plainTitle else { return }
        plainTitle = title
        setAccessibilityLabel(title)
        applyStyle()
        invalidateIntrinsicContentSize()
    }

    /// Lights or unlights the button as the pointer would (tests).
    func showHover(_ hovering: Bool) { changeHover { $0.hovering = hovering } }

    private func changeHover(_ change: (inout ChromeHover.State) -> Void) {
        var state = hover.state
        change(&state)
        guard state != hover.state else { return }
        hover.state = state
        applyStyle()
    }

    public override func layout() {
        super.layout()
        let radius = fittedRadius
        let key = LayoutKey(boundsSize: bounds.size, radius: radius, restsOnFill: restsOnFill)
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if hover.cornerRadius != radius { hover.cornerRadius = radius }
        if restsOnFill, layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        hover.layout()
    }

    public override func mouseDown(with event: NSEvent) {
        changeHover { $0.pressed = true }
        super.mouseDown(with: event)
        changeHover { $0.pressed = false }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hover.refresh(animated: false)
        applyStyle()
    }
}
