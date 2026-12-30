import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `Menu`: a borderless pull-down, its `title` and a chevron in the title's ink (as AppKit's pull-down draws it), that opens its `menu` items (the same
/// entries as a context menu) under itself on a click; a pick sends `menu {path}`. Hover and press
/// paint the shared chrome fill, as a `Button` does.
final class AppSceneMenuNSView: AppSceneNodeNSView {
    private let title = ChromeLabel(labelWithString: "")
    private let chevron = NSImageView()
    private let fill = CALayer()
    private var pointerHover: PointerHover?
    private var isHovered = false
    struct TitleMetricsKey: Equatable {
        let text: String
        let font: NSFont?
        let scale: CGFloat
    }

    struct FillPaintState: Equatable {
        let color: CGColor?
        let hovered: Bool
    }

    /// The pull-down's target: menu items hold their target weakly.
    private var owner: AppSceneContextMenu?
    private var cachedMenuProp: AppJSON?
    private(set) var cachedTitleSize: (key: TitleMetricsKey, size: NSSize)?
    private(set) var appliedAccessibilityLabel: String?
    private var hasAppliedAccessibilityLabel = false
    private(set) var appliedInkColor: CGColor?
    private(set) var appliedFillPaintState: FillPaintState?

    private static let fillActions: [String: any CAAction] = [
        "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(),
    ]

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        fill.actions = Self.fillActions
        fill.cornerCurve = .continuous
        layer?.addSublayer(fill)
        title.font = Typography.body
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        chevron.image = Self.cachedChevronImage
        chevron.imageScaling = .scaleNone
        addSubview(title)
        addSubview(chevron)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuButton)
        pointerHover = PointerHover(self) { [weak self] hovering in
            self?.isHovered = hovering
            self?.needsDisplay = true
        }
    }

    /// AppKit's pull-down chevron: the system `chevron.down` at 10 points in the emphasis weight, so its stroke
    /// covers whole pixels at 1x and it reaches its title's tone (the pack's 9-point glyph stays lighter; a 2x
    /// display hides it).
    private static let cachedChevronImage: NSImage = {
        NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: TypeScale.emphasis))
            ?? NSImage.icon(symbol: "chevron.down", size: 9, style: .solid)
    }()

    /// The chevron's drawn size (its image's, placed on whole points so it stays crisp).
    private var chevronSize: CGSize { chevron.image?.size ?? CGSize(width: 9, height: 9) }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let rawTitle = node.string("title")
        let nextTitle = rawTitle ?? ""
        if title.stringValue != nextTitle { title.stringValue = nextTitle }
        if !hasAppliedAccessibilityLabel || appliedAccessibilityLabel != rawTitle {
            setAccessibilityLabel(rawTitle)
            appliedAccessibilityLabel = rawTitle
            hasAppliedAccessibilityLabel = true
        }
        let nextMenuProp = node.props["menu"]
        if owner == nil || cachedMenuProp != nextMenuProp {
            cachedMenuProp = nextMenuProp
            let entries = AppSceneContextMenu(items: nextMenuProp?.arrayValue ?? []) { [weak self] path in
                self?.send("menu", ["path": .array(path.map { .number(Double($0)) })])
            }
            owner = entries
            menu = entries.menu
        }
    }

    override var isTappable: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard !node.flag("disabled"), let menu else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + PopupPlacement.defaultGap), in: self)
    }

    override func accessibilityPerformPress() -> Bool { accessibilityPerformShowMenu() }

    override func accessibilityPerformShowMenu() -> Bool {
        guard !node.flag("disabled"), let menu else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + PopupPlacement.defaultGap), in: self)
        return true
    }

    private func currentTitleSize() -> NSSize {
        let key = TitleMetricsKey(text: title.stringValue, font: title.font, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedTitleSize, cached.key == key { return cached.size }
        let size = title.naturalSize
        cachedTitleSize = (key, size)
        return size
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override var contentNaturalWidth: CGFloat? {
        ceil(currentTitleSize().width) + Metrics.space1 + ceil(chevronSize.width) + 2 * Metrics.space2
    }

    override func contentHeight(width: CGFloat) -> CGFloat { max(ceil(currentTitleSize().height) + 2 * Metrics.space1, Metrics.iconSize + Metrics.space2) }

    override func layoutContent(in rect: CGRect) {
        if fill.frame != rect { fill.frame = rect }
        let radius = Metrics.itemCornerRadius
        if fill.cornerRadius != radius { fill.cornerRadius = radius }
        let inner = rect.insetBy(dx: Metrics.space2, dy: 0)
        let size = chevronSize
        let chevronRect = CGRect(x: (inner.maxX - size.width).rounded(.down), y: (rect.midY - size.height / 2).rounded(.down),
                                 width: size.width, height: size.height)
        if chevron.frame != chevronRect { chevron.frame = chevronRect }
        let height = ceil(currentTitleSize().height)
        let titleRect = CGRect(x: inner.minX, y: rect.midY - height / 2, width: max(0, chevronRect.minX - Metrics.space1 - inner.minX),
                               height: height).integral
        if title.frame != titleRect { title.frame = titleRect }
    }

    override func paint() {
        performWithTheme {
            let ink = Palette.textPrimary
            let inkCG = ink.cgColor
            if appliedInkColor != inkCG || title.textColor == nil || chevron.contentTintColor == nil {
                title.textColor = ink
                chevron.contentTintColor = ink
                appliedInkColor = inkCG
            }
            let hovered = isHovered && !node.flag("disabled")
            let targetFill = ChromeHover.fillColor(ChromeHover.State(hovering: hovered, pressed: false))
            let targetFillCG = targetFill?.cgColor
            let fillState = FillPaintState(color: targetFillCG, hovered: hovered)
            let liveFillMatches = targetFillCG == nil
                ? (fill.backgroundColor == nil || (fill.backgroundColor?.alpha ?? 0) == 0)
                : fill.backgroundColor == targetFillCG
            if appliedFillPaintState != fillState || !liveFillMatches {
                ChromeHover.paint(fill, targetFill, animated: window != nil, pressed: false)
                appliedFillPaintState = fillState
            }
        }
    }
}
