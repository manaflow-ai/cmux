import AppKit
import CmuxNextDesign
import QuartzCore

/// A tab's color in a Debug color style (`appearance.colorStyle`, ``ColorStyle/tabMark``; Lawrence 2026-12-04, "show me
/// many variations and i will pick the best one"): an underline, a bar, a wash, a glass tint, a fade or a dot on the
/// icon's corner, or the title in the color. ``TabColorMark/icon`` (the app's look) tints the icon instead and draws
/// no mark. One layer, made only for a tab with a color and a style that draws one.
extension TabCell {
    /// The style this cell draws a tab color in: the strip's (a playground row), else the Debug tunable.
    var colorStyle: ColorStyle { metrics.colorStyle ?? ColorStyle.tunable.value }

    /// The icon takes the tab's color: today's look, or a title-colored style on a tab that draws no title (a pinned
    /// tile, a tab too narrow for its name), which would otherwise show no color at all.
    var tintsIcon: Bool {
        switch colorStyle.tabMark {
        case .icon: true
        case .title: !visibility.showsTitle
        default: false
        }
    }

    /// The mark's layer kind for this tab now; nil when it draws none (no color, or the icon or title carries it).
    private var drawnColorMark: TabColorMark? {
        guard item.tint != nil else { return nil }
        let mark = colorStyle.tabMark
        return mark == .icon || mark == .title ? nil : mark
    }

    /// Lays the mark out for the pill and the icon's frame (`layoutParts`).
    func layoutColorMark(pill: CGRect, iconFrame: CGRect, showsIcon: Bool) {
        guard let kind = drawnColorMark else {
            removeColorMark()
            return
        }
        let mark = colorMarkLayer(kind)
        let radius = backgroundLayer.cornerRadius
        (mark.cornerRadius, mark.maskedCorners, mark.cornerCurve) = (radius, backgroundLayer.maskedCorners, backgroundLayer.cornerCurve)
        mark.isHidden = false
        switch kind {
        case .underline:
            // A short pill centered under the title's line: Safari's tab-group underline, held to the pill's middle.
            let width = pixel(max(14, min(48, pill.width * 0.32))), height: CGFloat = 2.5
            mark.frame = CGRect(x: pixel(pill.midX - width / 2), y: pixel(pill.maxY - height - 2), width: width, height: height)
            mark.cornerRadius = height / 2
            mark.maskedCorners = Self.allCorners
        case .bar:
            // The whole bottom edge, inside the pill's corners, square-ended: the boldest mark.
            let inset = min(radius, pill.width / 4), height: CGFloat = 3
            mark.frame = CGRect(x: pill.minX + inset, y: pill.maxY - height, width: max(0, pill.width - 2 * inset), height: height)
            mark.cornerRadius = 0
        case .fill, .glass, .fade:
            mark.frame = pill
        case .badge:
            // The icon's top trailing corner: its bottom trailing one holds the theme badge and a working spinner.
            // The cell's geometry runs top-down (a folder tab's foot grows its pill's maxY into the card).
            let side: CGFloat = 7
            mark.frame = CGRect(x: pixel(iconFrame.maxX - side + 1.5), y: pixel(iconFrame.minY - 1.5), width: side, height: side)
            mark.cornerRadius = side / 2
            mark.maskedCorners = Self.allCorners
            mark.isHidden = !showsIcon
        case .icon, .title:
            break
        }
    }

    /// Colors the mark and, for ``TabColorMark/title``, the title (theme-scoped, from `applyColors`, after the title's
    /// own ink is set).
    func applyColorMark() {
        guard let tint = item.tint else { return }
        let style = colorStyle, tokens = themeScope.tokens
        if style.tabMark == .title {
            // Fitted on the strip's own chrome and every state fill over it, so it holds 4.5:1 and one color.
            guard visibility.showsTitle else { return }
            titleLayer.foregroundColor = tint.titleColor(style.palette, on: .chrome).cgColor
            return
        }
        guard let kind = drawnColorMark, let mark = colorMark?.layer else { return }
        let color = tint.styleRGB(style.palette, tokens: tokens).nsColor
        func ink(_ alpha: CGFloat) -> CGColor { color.withAlphaComponent(min(1, alpha)).cgColor }
        // A wash steps up with the tab's state, as the row's does: rest, hovered, selected.
        let step: CGFloat = fillsSelection ? 1.8 : isHovered ? 1.3 : 1
        mark.borderWidth = 0
        switch kind {
        case .underline, .bar:
            mark.colors = [ink(1), ink(1)]
        case .fill:
            let alpha = (style.palette == .pastel ? 0.22 : 0.14) * step
            mark.colors = [ink(alpha), ink(alpha)]
        case .fade:
            let alpha = 0.30 * step
            (mark.startPoint, mark.endPoint) = Self.topDown(mark)
            mark.colors = [ink(alpha), ink(alpha * 0.5), ink(alpha * 0.12), ink(0)]
            mark.locations = [0, 0.3, 0.6, 0.85]
        case .glass:
            let alpha = 0.16 * step
            (mark.startPoint, mark.endPoint) = Self.topDown(mark)
            let lit = color.blended(withFraction: 0.45, of: .white) ?? color
            mark.colors = [lit.withAlphaComponent(min(1, alpha * 1.9)).cgColor, ink(alpha * 1.35), ink(alpha * 0.75)]
            mark.locations = [0, 0.1, 1]
            mark.borderWidth = Metrics.dividerThickness
            mark.borderColor = ink(alpha * 1.6)
        case .badge:
            mark.colors = [ink(1), ink(1)]
            // Finder's tag: a hairline a shade darker. The dot: a ring of the bar's own color, so it reads off the icon.
            if style.palette == .finder {
                mark.borderWidth = Metrics.dividerThickness
                mark.borderColor = (color.blended(withFraction: 0.28, of: .black) ?? color).cgColor
            } else {
                mark.borderWidth = 1.5
                mark.borderColor = GroupColor.stateFill(on: .chrome, selected: fillsSelection, hovered: isHovered).cgColor
            }
        case .icon, .title:
            break
        }
    }

    /// The mark's layer, made or moved for `kind`: a dot draws over the icon, every other mark under the icon and title.
    private func colorMarkLayer(_ kind: TabColorMark) -> CAGradientLayer {
        if let colorMark, colorMark.kind == kind { return colorMark.layer }
        let mark = colorMark?.layer ?? {
            let made = CAGradientLayer()
            made.actions = Self.noActions.merging(["colors": NSNull(), "locations": NSNull(), "borderColor": NSNull(),
                                                   "borderWidth": NSNull()]) { own, _ in own }
            return made
        }()
        if kind == .badge { layer.insertSublayer(mark, above: iconLayer) } else { layer.insertSublayer(mark, above: backgroundLayer) }
        (mark.startPoint, mark.endPoint, mark.locations) = (CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1), nil)
        colorMark = (mark, kind)
        // A new mark takes its colors now, inside the cell's theme.
        themeScope.perform { applyColorMark() }
        return mark
    }

    private func removeColorMark() {
        colorMark?.layer.removeFromSuperlayer()
        colorMark = nil
    }

    /// A gradient's start and end from the cell's visual top to its bottom. The cell's tree is flipped (its geometry
    /// runs top-down), and in it a gradient's unit y of 1 is the visual top: the gallery shots measured the fade's
    /// color at the bottom with the row's rule (`contentsAreFlipped() ? 0 : 1`).
    private static func topDown(_ layer: CALayer) -> (CGPoint, CGPoint) {
        let top: CGFloat = layer.contentsAreFlipped() ? 1 : 0
        return (CGPoint(x: 0.5, y: top), CGPoint(x: 0.5, y: 1 - top))
    }

    private static let allCorners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}
