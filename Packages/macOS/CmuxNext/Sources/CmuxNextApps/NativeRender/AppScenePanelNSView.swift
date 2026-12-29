import AppKit
import CmuxNextDesign

/// `Panel`: a group on the app's card surface with the card's padding and radius, and an optional
/// `title` in the caption style. `glass` (the default) is the sidebar cards' surface (`CardSurfaceView`,
/// tinted with the theme); `card` is the opaque elevated fill with a separator hairline. Children
/// stack vertically with `spacing` (the kit's `space2` by default).
final class AppScenePanelNSView: AppSceneNodeNSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct PaintKey: Equatable {
        let text: ColorKey
        let fill: ColorKey
        let border: ColorKey
        let scale: CGFloat
    }

    private let surface = CardSurfaceView(cornerRadius: Metrics.surfaceCornerRadius)
    private let card = CALayer()
    private let title = ChromeLabel(labelWithString: "")
    private let content = PanelContentView()
    private var cachedTitleSize: (text: String, font: NSFont?, size: CGSize)?
    private var appliedPaintKey: PaintKey?
    var measureTitleSize: @MainActor (ChromeLabel) -> CGSize = { $0.naturalSize }
    var onPaint: (@MainActor () -> Void)?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        surface.takesThemeTint = true
        card.cornerCurve = .continuous
        card.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "borderColor": NSNull()]
        layer?.addSublayer(card)
        title.font = Typography.caption
        title.maximumNumberOfLines = 1
        [title, content].forEach(addSubview)
        showSurface()
    }

    override var childHost: NSView { content }
    override var hostsChildrenInSelf: Bool { false }

    private var isCard: Bool { node.string("style") == "card" }
    private var spacing: CGFloat { node.number("spacing").map { CGFloat($0) } ?? Metrics.space2 }
    private var hasTitle: Bool { !(node.string("title") ?? "").isEmpty }
    private var outer: CGFloat { Metrics.space3 }
    private var inner: CGFloat { Metrics.space3 }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let nextTitle = node.string("title") ?? ""
        if title.stringValue != nextTitle {
            title.stringValue = nextTitle
            cachedTitleSize = nil
        }
        let nextTitleHidden = !hasTitle
        if title.isHidden != nextTitleHidden { title.isHidden = nextTitleHidden }
        showSurface()
        let nextCardHidden = !isCard
        if card.isHidden != nextCardHidden { card.isHidden = nextCardHidden }
    }

    private func resolvedTitleSize() -> CGSize {
        let text = title.stringValue
        let font = title.font
        if let cached = cachedTitleSize, cached.text == text, cached.font == font {
            return cached.size
        }
        let size = measureTitleSize(title)
        cachedTitleSize = (text, font, size)
        return size
    }

    /// The glass surface is in the view only for `glass`: a `card` panel has no sidebar card surface, hidden or not.
    private func showSurface() {
        if isCard {
            surface.removeFromSuperview()
        } else if surface.superview !== self {
            addSubview(surface, positioned: .below, relativeTo: nil)
        }
    }

    override func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let textColor = Palette.textSecondary
            let fillColor = Palette.hoverFill
            let borderColor = Palette.separator
            let key: PaintKey?
            if let tKey = ColorKey(textColor, in: effectiveAppearance),
               let fKey = ColorKey(fillColor, in: effectiveAppearance),
               let bKey = ColorKey(borderColor, in: effectiveAppearance) {
                key = PaintKey(text: tKey, fill: fKey, border: bKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedPaintKey == key { return }
            title.textColor = textColor
            // An inline card on the sidebar: a translucent tint over the sidebar, never an opaque fill.
            effectiveAppearance.performAsCurrentDrawingAppearance {
                card.backgroundColor = fillColor.cgColor
                card.borderColor = borderColor.cgColor
            }
            appliedPaintKey = key
            onPaint?()
        }
    }

    /// The pieces stacked inside the card: the title, then each child.
    private func rows(width: CGFloat) -> [(view: NSView, height: CGFloat)] {
        let inside = max(0, width - 2 * outer - 2 * inner)
        var out: [(NSView, CGFloat)] = []
        if hasTitle { out.append((title, ceil(resolvedTitleSize().height))) }
        for child in childViews { out.append((child, child.height(width: min(child.naturalWidth ?? inside, inside)))) }
        return out
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        let rows = rows(width: width)
        return rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1)) + 2 * inner
    }

    override func layoutContent(in rect: CGRect) {
        let box = rect.insetBy(dx: outer, dy: 0)
        let corner = Metrics.surfaceCornerRadius
        if surface.frame != box { surface.frame = box }
        if surface.cornerRadius != corner { surface.cornerRadius = corner }
        if content.frame != box { content.frame = box }
        if card.frame != box || card.cornerRadius != corner || card.borderWidth != 1 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            card.frame = box
            card.cornerRadius = corner
            card.borderWidth = 1
            CATransaction.commit()
        }
        let inside = max(0, box.width - 2 * inner)
        var y = inner
        for (view, height) in rows(width: rect.width) {
            let width = (view as? AppSceneNodeNSView)?.naturalWidth.map { min($0, inside) } ?? inside
            let frame = CGRect(x: inner, y: y, width: width, height: height)
            // The title is this view's subview; children live in `content`, whose origin is the card's.
            view.frame = view === title ? frame.offsetBy(dx: box.minX, dy: box.minY) : frame
            y += height + spacing
        }
    }
}

/// The panel's children's parent, top-down like the rest of the renderer.
private final class PanelContentView: NSView {
    nonisolated override var isFlipped: Bool { true }
}
