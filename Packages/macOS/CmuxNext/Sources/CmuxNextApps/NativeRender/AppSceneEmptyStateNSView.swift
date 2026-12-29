import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `EmptyState`: a quiet glyph (`symbol`, tertiary), a `title` (emphasized, secondary) and an
/// optional `message` (caption, tertiary, wrapping), centered, with the kit's padding.
final class AppSceneEmptyStateNSView: AppSceneNodeNSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct PaintKey: Equatable {
        let secondary: ColorKey
        let tertiary: ColorKey
        let scale: CGFloat
    }

    private let glyph = NSImageView()
    private let title = ChromeLabel(wrappingLabelWithString: "")
    private let message = ChromeLabel(wrappingLabelWithString: "")
    private var renderedGlyph: (symbol: String, size: CGFloat)?
    private var cachedTitleHeight: (text: String, font: NSFont?, width: CGFloat, height: CGFloat)?
    private var cachedMessageHeight: (text: String, font: NSFont?, width: CGFloat, height: CGFloat)?
    private var appliedPaintKey: PaintKey?
    var resolveGlyph: @MainActor (String, CGFloat) -> NSImage = { NSImage.icon(symbol: $0, size: $1) }
    var measureWrappedHeight: @MainActor (ChromeLabel, CGFloat) -> CGFloat = { ceil($0.size(forWidth: $1).height) }
    var onPaint: (@MainActor () -> Void)?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        glyph.imageScaling = .scaleProportionallyDown
        title.font = Typography.bodyEmphasized
        message.font = Typography.caption
        for label in [title, message] { label.alignment = .center }
        [glyph, title, message].forEach(addSubview)
    }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let titleFont = Typography.bodyEmphasized
        if title.font != titleFont {
            title.font = titleFont
            cachedTitleHeight = nil
        }
        let messageFont = Typography.caption
        if message.font != messageFont {
            message.font = messageFont
            cachedMessageHeight = nil
        }
        if let symbol = node.string("symbol") {
            let side = Metrics.iconSize
            if renderedGlyph?.symbol != symbol || renderedGlyph?.size != side || glyph.image == nil {
                glyph.image = resolveGlyph(symbol, side)
                renderedGlyph = (symbol, side)
            }
        } else if renderedGlyph != nil || glyph.image != nil {
            glyph.image = nil
            renderedGlyph = nil
        }
        let glyphHidden = glyph.image == nil
        if glyph.isHidden != glyphHidden { glyph.isHidden = glyphHidden }
        let nextTitle = node.string("title") ?? ""
        if title.stringValue != nextTitle {
            title.stringValue = nextTitle
            cachedTitleHeight = nil
        }
        let nextMessage = node.string("message") ?? ""
        if message.stringValue != nextMessage {
            message.stringValue = nextMessage
            cachedMessageHeight = nil
        }
        let messageHidden = nextMessage.isEmpty
        if message.isHidden != messageHidden { message.isHidden = messageHidden }
    }

    override func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let key: PaintKey?
            if let secondaryKey = ColorKey(secondary), let tertiaryKey = ColorKey(tertiary) {
                key = PaintKey(secondary: secondaryKey, tertiary: tertiaryKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedPaintKey == key { return }
            glyph.contentTintColor = tertiary
            title.textColor = secondary
            message.textColor = tertiary
            appliedPaintKey = key
            onPaint?()
        }
    }

    private var pad: CGFloat { Metrics.space4 }

    private func resolvedTitleHeight(width: CGFloat) -> CGFloat {
        let text = title.stringValue
        let font = title.font
        if let cached = cachedTitleHeight, cached.text == text, cached.font == font, cached.width == width {
            return cached.height
        }
        let height = measureWrappedHeight(title, width)
        cachedTitleHeight = (text, font, width, height)
        return height
    }

    private func resolvedMessageHeight(width: CGFloat) -> CGFloat {
        let text = message.stringValue
        let font = message.font
        if let cached = cachedMessageHeight, cached.text == text, cached.font == font, cached.width == width {
            return cached.height
        }
        let height = measureWrappedHeight(message, width)
        cachedMessageHeight = (text, font, width, height)
        return height
    }

    /// The pieces' heights at `width`, top to bottom, with the gaps between them.
    private func parts(width: CGFloat) -> [(view: NSView, height: CGFloat)] {
        let inner = max(0, width - 2 * pad)
        var out: [(NSView, CGFloat)] = []
        if !glyph.isHidden { out.append((glyph, Metrics.iconSize)) }
        out.append((title, resolvedTitleHeight(width: inner)))
        if !message.isHidden { out.append((message, resolvedMessageHeight(width: inner))) }
        return out
    }

    override func contentHeight(width: CGFloat) -> CGFloat {
        let parts = parts(width: width)
        return parts.reduce(0) { $0 + $1.height } + Metrics.space2 * CGFloat(max(0, parts.count - 1)) + 2 * pad
    }

    override func layoutContent(in rect: CGRect) {
        var y = rect.minY + pad
        let inner = max(0, rect.width - 2 * pad)
        for (view, height) in parts(width: rect.width) {
            let width = view === glyph ? Metrics.iconSize : inner
            let nextFrame = CGRect(x: rect.minX + (rect.width - width) / 2, y: y, width: width, height: height).integral
            if view.frame != nextFrame { view.frame = nextFrame }
            y += height + Metrics.space2
        }
    }
}
