import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// `Row`: the sidebar's own row, drawn as a pinned or workspace row draws (``AppSceneRowMetrics``):
/// a fill inset from the section's edges with the rows' corner, the leading glyph in the icon column,
/// the title in the rows' title font and primary ink, an optional detail line, and a trailing badge,
/// unread dot or accessory. The fill follows the shared chrome states (`ChromeHover`): hover and press
/// for a row with an `onTap` handler, the selection fill for a `selected` row, fading on pointer
/// changes. Hover and press stay local (no round trip to the script); a click sends `tap`.
final class AppSceneRowNSView: AppSceneNodeNSView {
    let pill = CALayer()
    let icon = NSImageView()
    let title = ChromeLabel(labelWithString: "")
    let subtitle = ChromeLabel(labelWithString: "")
    let badge = AppSceneBadgeLabel()
    let accessory = NSImageView()
    let unreadDot = CALayer()
    private var pointerHover: PointerHover?
    private var isHovered = false
    struct ContentPaintState: Equatable {
        let primaryColor: CGColor
        let secondaryColor: CGColor
        let tintColor: CGColor
        let tertiaryColor: CGColor
    }

    private var isPressed = false
    private var fadesNextFill = false
    private(set) var appliedContentPaintState: ContentPaintState?
    /// The detail line's height for the last caption font (one TextKit measure per font change).
    private var detailLine: (font: NSFont, height: CGFloat)?
    private var renderedIcon: (symbol: String, size: CGFloat)?
    private var renderedAccessory: (symbol: String, size: CGFloat)?
    var resolveIcon: @MainActor (String, CGFloat) -> NSImage = { NSImage.icon(symbol: $0, size: $1) }

    private static let decorationActions: [String: any CAAction] = [
        "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(),
    ]

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        for decoration in [pill, unreadDot] {
            decoration.actions = Self.decorationActions
            decoration.cornerCurve = .continuous
            layer?.addSublayer(decoration)
        }
        icon.imageScaling = .scaleProportionallyDown
        accessory.imageScaling = .scaleProportionallyDown
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        [icon, title, subtitle, badge, accessory].forEach(addSubview)
        setAccessibilityElement(true)
        focusRingType = .none
        pointerHover = PointerHover(self) { [weak self] hovering in self?.hoverChanged(hovering) }
    }

    override func configure(_ node: AppSceneNode) {
        let selectionChanged = node.flag("selected") != self.node.flag("selected")
        super.configure(node)
        if selectionChanged { fadesNextFill = false }
        let metrics = AppSceneRowMetrics.current
        let titleText = node.string("title") ?? ""
        if title.stringValue != titleText { title.stringValue = titleText }
        let titleFont = metrics.titleFont(emphasized: node.flag("unread"))
        if title.font != titleFont { title.font = titleFont }
        let detail = node.string("subtitle").flatMap { $0.isEmpty ? nil : $0 }
        let detailText = detail ?? ""
        if subtitle.stringValue != detailText { subtitle.stringValue = detailText }
        if subtitle.isHidden != (detail == nil) { subtitle.isHidden = detail == nil }
        if subtitle.font != metrics.captionFont { subtitle.font = metrics.captionFont }
        if let symbol = node.string("symbol") {
            let side = metrics.glyphSide
            if renderedIcon?.symbol != symbol || renderedIcon?.size != side || icon.image == nil {
                icon.image = resolveIcon(symbol, side)
                renderedIcon = (symbol, side)
            }
        } else if renderedIcon != nil || icon.image != nil {
            icon.image = nil
            renderedIcon = nil
        }
        if icon.isHidden != (icon.image == nil) { icon.isHidden = icon.image == nil }
        if let accessorySymbol = node.string("accessory") {
            let side = Metrics.smallIconSize
            if renderedAccessory?.symbol != accessorySymbol || renderedAccessory?.size != side || accessory.image == nil {
                accessory.image = resolveIcon(accessorySymbol, side)
                renderedAccessory = (accessorySymbol, side)
            }
        } else if renderedAccessory != nil || accessory.image != nil {
            accessory.image = nil
            renderedAccessory = nil
        }
        if accessory.isHidden != (accessory.image == nil) { accessory.isHidden = accessory.image == nil }
        badge.configure(text: node.string("badge"), tone: node.props["tint"])
        setAccessibilityRole(isTappable ? .button : .staticText)
        setAccessibilityLabel(title.stringValue)
        setAccessibilityValue(detail)
        setAccessibilitySelected(node.flag("selected"))
        performWithTheme { paintContent() }
    }

    private var hasDetail: Bool { !subtitle.isHidden }

    private func detailLineHeight(_ metrics: AppSceneRowMetrics) -> CGFloat {
        let font = metrics.captionFont
        if let detailLine, detailLine.font == font { return detailLine.height }
        let height = ceil(Typography.defaultLineHeight(for: font))
        detailLine = (font, height)
        return height
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        let metrics = AppSceneRowMetrics.current
        return metrics.rowHeight(detailLineHeight: hasDetail ? detailLineHeight(metrics) : nil)
    }

    private func place(_ view: NSView, _ rect: CGRect) { if view.frame != rect { view.frame = rect } }

    override func layoutContent(in rect: CGRect) {
        let metrics = AppSceneRowMetrics.current
        let midY = rect.midY, lead = rect.minX + 2 * metrics.inset, glyph = metrics.glyphSide
        place(icon, CGRect(x: lead + (metrics.iconColumn - glyph) / 2, y: midY - glyph / 2, width: glyph, height: glyph).integral)

        // Trailing marks, right to left: the accessory, then the badge or the unread dot.
        var trailing = rect.minX + metrics.trailingX(width: rect.width)
        if !accessory.isHidden {
            let side = Metrics.smallIconSize
            place(accessory, CGRect(x: trailing - side, y: midY - side / 2, width: side, height: side).integral)
            trailing -= side + Metrics.space2
        }
        let dot = Metrics.space4, showsDot = badge.isHidden && node.flag("unread")
        var dotFrame = unreadDot.frame
        if !badge.isHidden {
            let size = badge.fittingSize
            place(badge, CGRect(x: trailing - size.width, y: midY - size.height / 2, width: size.width, height: size.height).integral)
            trailing -= size.width + Metrics.space2
        } else if showsDot {
            dotFrame = CGRect(x: trailing - dot, y: midY - dot / 2, width: dot, height: dot)
            trailing -= dot + Metrics.space2
        }
        let pillFrame = CGRect(x: rect.minX + metrics.inset, y: rect.minY, width: max(0, rect.width - 2 * metrics.inset), height: rect.height)
        let pillRadius = metrics.cornerRadius, dotRadius = dot / 2
        if pill.frame != pillFrame || pill.cornerRadius != pillRadius || unreadDot.isHidden != !showsDot
            || (showsDot && (unreadDot.frame != dotFrame || unreadDot.cornerRadius != dotRadius)) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if pill.frame != pillFrame { pill.frame = pillFrame }
            if pill.cornerRadius != pillRadius { pill.cornerRadius = pillRadius }
            if unreadDot.isHidden != !showsDot { unreadDot.isHidden = !showsDot }
            if showsDot {
                if unreadDot.frame != dotFrame { unreadDot.frame = dotFrame }
                if unreadDot.cornerRadius != dotRadius { unreadDot.cornerRadius = dotRadius }
            }
            CATransaction.commit()
        }

        // The label's 2 pt line fragment padding sits left of the text column, so the ink starts on it.
        let textX = rect.minX + metrics.textX(hasIcon: !icon.isHidden) - Self.labelInset
        let textWidth = max(0, trailing - textX)
        let titleHeight = ceil(title.naturalSize.height)
        if hasDetail {
            let detailHeight = ceil(subtitle.naturalSize.height)
            let top = midY - (titleHeight + detailLineHeight(metrics)) / 2
            place(title, CGRect(x: textX, y: top, width: textWidth, height: titleHeight).integral)
            place(subtitle, CGRect(x: textX, y: top + titleHeight, width: textWidth, height: detailHeight).integral)
        } else {
            place(title, CGRect(x: textX, y: midY - titleHeight / 2, width: textWidth, height: titleHeight).integral)
        }
    }

    /// A chrome label's line fragment padding: its frame starts this far left of its first glyph.
    static let labelInset: CGFloat = 2

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { performWithTheme { paintContent() } }
    }

    override func paint() {
        performWithTheme {
            let state = ChromeHover.State(hovering: isHovered && isTappable, pressed: isPressed, selected: node.flag("selected"))
            ChromeHover.paint(pill, ChromeHover.fillColor(state), animated: fadesNextFill && window != nil)
            fadesNextFill = false
            paintContent()
        }
    }

    /// The text, icon and badge colors from the theme in scope: on each configure (so a row reads
    /// right before its first draw) and on each draw (appearance and theme changes).
    private func paintContent() {
        let primary = Palette.textPrimary
        let secondary = Palette.textSecondary
        let tint = node.props["tint"]?.sceneColor ?? (node.flag("selected") ? primary : secondary)
        let tertiary = Palette.textTertiary
        let primaryCG = primary.cgColor
        let nextState = ContentPaintState(
            primaryColor: primaryCG,
            secondaryColor: secondary.cgColor,
            tintColor: tint.cgColor,
            tertiaryColor: tertiary.cgColor
        )
        if appliedContentPaintState != nextState || unreadDot.backgroundColor != primaryCG {
            title.textColor = primary
            subtitle.textColor = secondary
            icon.contentTintColor = tint
            accessory.contentTintColor = tertiary
            if unreadDot.backgroundColor != primaryCG { unreadDot.backgroundColor = primaryCG }
            appliedContentPaintState = nextState
        }
        badge.applyColors()
    }

    private func hoverChanged(_ hovering: Bool) {
        guard hovering != isHovered else { return }
        isHovered = hovering
        if !hovering { isPressed = false }
        fadesNextFill = true
        needsDisplay = true
    }

    override func pressChanged(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        fadesNextFill = true
        needsDisplay = true
    }
}
