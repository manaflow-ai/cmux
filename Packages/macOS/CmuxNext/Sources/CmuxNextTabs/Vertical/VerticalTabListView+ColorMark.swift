import AppKit
import CmuxNextDesign

/// A tab's color in the vertical tab list under a Debug color style (`appearance.colorStyle`), the list's form of
/// `TabCell+ColorMark`: an underline or bar becomes a stripe on the row's leading edge, a wash, glass tint or fade
/// tints the row, a dot sits on the icon's corner, a colored title takes the color. ``ColorStyle/current`` draws
/// none of them (the icon takes the color). Theme-scoped: drawn inside `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's mark under its fill's content: a stripe or a wash.
    func drawColorMark(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat) {
        guard let token = item.tint else { return }
        let style = ColorStyle.tunable.value
        let color = token.styleColor(style.palette)
        let step: CGFloat = selected ? 1.8 : hovered ? 1.3 : 1
        let shape = NSBezierPath(roundedRect: frame, xRadius: metrics.cornerRadius, yRadius: metrics.cornerRadius)
        switch style.tabMark {
        case .underline, .bar:
            let width: CGFloat = style.tabMark == .bar ? 3 : 2.5, inset: CGFloat = style.tabMark == .bar ? 0 : 4
            color.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: CGRect(x: frame.minX + 1, y: frame.minY + inset, width: width, height: frame.height - 2 * inset),
                         xRadius: width / 2, yRadius: width / 2).fill()
        case .fill, .glass:
            let base: CGFloat = style.palette == .pastel ? 0.22 : style.tabMark == .glass ? 0.2 : 0.14
            color.withAlphaComponent(base * step * alpha).setFill()
            shape.fill()
        case .fade:
            let a = 0.3 * step * alpha
            NSGradient(colors: [color.withAlphaComponent(a), color.withAlphaComponent(a * 0.3), color.withAlphaComponent(0)],
                       atLocations: [0, 0.35, 0.7], colorSpace: .sRGB)?.draw(in: shape, angle: 0)
        case .badge, .title, .icon:
            break
        }
    }

    /// The icon's color: today's look tints it, and so does a title-colored style on a row that draws no title.
    func iconTint(_ item: TabItem, iconOnly: Bool) -> NSColor? {
        let style = ColorStyle.tunable.value
        guard style.tabMark == .icon || (style.tabMark == .title && iconOnly) else { return nil }
        return item.tint?.styleColor(style.palette)
    }

    /// The dot on the icon's top trailing corner (``TabColorMark/badge``), ringed in the row's own fill so it reads off
    /// the icon.
    func drawColorBadge(_ item: TabItem, iconFrame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat) {
        let style = ColorStyle.tunable.value
        guard style.tabMark == .badge, let token = item.tint else { return }
        let side: CGFloat = 7
        let dot = CGRect(x: iconFrame.maxX - side + 1.5, y: iconFrame.minY - 1.5, width: side, height: side)
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let ground = GroupColor.ground(tokens)
        let under = selected ? tokens.selectionFill : hovered ? tokens.hoverFill : nil
        (under.map { $0.composited(over: ground) } ?? ground).withAlpha(1).nsColor.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
        token.styleColor(style.palette).withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    /// The title's ink: the color, fitted to 4.5:1, under ``ColorStyle/coloredTitle``; else primary or secondary.
    func titleInk(_ item: TabItem, selected: Bool) -> NSColor {
        let text = selected ? Palette.textPrimary : Palette.textSecondary
        let style = ColorStyle.tunable.value
        guard style.tabMark == .title, let token = item.tint else { return text }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return token.textRGB(style.palette, tokens: tokens, on: GroupColor.titleSurfaces(tokens, over: GroupColor.ground(tokens))).nsColor
    }
}
