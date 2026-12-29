import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `EmptyState`: a quiet glyph (`symbol`, tertiary), a `title` (emphasized, secondary) and an
/// optional `message` (caption, tertiary, wrapping), centered, with the kit's padding.
final class AppSceneEmptyStateNSView: AppSceneNodeNSView {
    struct PaintState: Equatable {
        let tertiaryColor: CGColor
        let secondaryColor: CGColor
    }

    struct PartsKey: Equatable {
        let width: CGFloat
        let title: String
        let message: String
        let hasGlyph: Bool
        let hasMessage: Bool
        let pad: CGFloat
        let iconSize: CGFloat
    }

    private let glyph = NSImageView()
    private let title = ChromeLabel(wrappingLabelWithString: "")
    private let message = ChromeLabel(wrappingLabelWithString: "")
    private(set) var appliedSymbol: (symbol: String, size: CGFloat)?
    private(set) var appliedPaintState: PaintState?
    private(set) var cachedPartsKey: PartsKey?
    private var cachedParts: [(view: NSView, height: CGFloat)] = []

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
        let iconSize = Metrics.iconSize
        if let symbol = node.string("symbol") {
            if appliedSymbol?.symbol != symbol || appliedSymbol?.size != iconSize || glyph.image == nil {
                glyph.image = NSImage.icon(symbol: symbol, size: iconSize)
                appliedSymbol = (symbol, iconSize)
            }
        } else if appliedSymbol != nil || glyph.image != nil {
            glyph.image = nil
            appliedSymbol = nil
        }
        let hideGlyph = glyph.image == nil
        if glyph.isHidden != hideGlyph { glyph.isHidden = hideGlyph }
        let nextTitle = node.string("title") ?? ""
        if title.stringValue != nextTitle { title.stringValue = nextTitle }
        let nextMessage = node.string("message") ?? ""
        if message.stringValue != nextMessage { message.stringValue = nextMessage }
        let hideMessage = nextMessage.isEmpty
        if message.isHidden != hideMessage { message.isHidden = hideMessage }
    }

    override func paint() {
        performWithTheme {
            let tertiary = Palette.textTertiary
            let secondary = Palette.textSecondary
            let nextState = PaintState(tertiaryColor: tertiary.cgColor, secondaryColor: secondary.cgColor)
            if appliedPaintState == nextState, glyph.contentTintColor != nil, title.textColor != nil { return }
            glyph.contentTintColor = tertiary
            title.textColor = secondary
            message.textColor = tertiary
            appliedPaintState = nextState
        }
    }

    private var pad: CGFloat { Metrics.space4 }

    /// The pieces' heights at `width`, top to bottom, with the gaps between them.
    private func parts(width: CGFloat) -> [(view: NSView, height: CGFloat)] {
        let iconSize = Metrics.iconSize
        let key = PartsKey(
            width: width,
            title: title.stringValue,
            message: message.stringValue,
            hasGlyph: !glyph.isHidden,
            hasMessage: !message.isHidden,
            pad: pad,
            iconSize: iconSize
        )
        if cachedPartsKey == key { return cachedParts }
        let inner = max(0, width - 2 * pad)
        var out: [(NSView, CGFloat)] = []
        if !glyph.isHidden { out.append((glyph, iconSize)) }
        out.append((title, ceil(title.size(forWidth: inner).height)))
        if !message.isHidden { out.append((message, ceil(message.size(forWidth: inner).height))) }
        cachedPartsKey = key
        cachedParts = out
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
