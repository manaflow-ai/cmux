import AppKit
import CmuxNextDesign

/// The trailing state of a palette row that flips a state (``PaletteToggleStyle``): "On" or "Off"
/// as plain text (with a dot in one style), an "On"/"Off" pill or a checkmark. Never a switch: the
/// row itself flips. Drawn directly (no subviews, no control): the row is a reused table cell and a
/// control there would take clicks and focus.
final class PaletteToggleBadgeView: NSView {
    /// Whether the state is on now.
    var isOn = false {
        didSet { if isOn != oldValue { needsDisplay = true } }
    }
    var style: PaletteToggleStyle = .stateWord {
        didSet {
            guard style != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    nonisolated override var isFlipped: Bool { true }

    private var word: String { isOn ? PaletteStrings.on : PaletteStrings.off }

    /// The dot before the word in ``PaletteToggleStyle/stateWordDot``.
    private var dotSide: CGFloat { max(5, round(Typography.caption.pointSize * 0.5)) }

    /// theme-scoped: read inside `performWithTheme` (draw) or for measuring. "On" takes the accent's lit
    /// ink (`litGlyph`, never the raw accent); "Off" the tertiary ink, or the secondary one in
    /// ``PaletteToggleStyle/stateWordStrongOff``.
    private func wordAttributes(on: Bool) -> [NSAttributedString.Key: Any] {
        let ink: NSColor = on ? (style == .wordPill ? Palette.textPrimary : Palette.litGlyph)
            : style == .stateWordStrongOff ? Palette.textSecondary : Palette.textTertiary
        return [.font: Typography.caption, .foregroundColor: ink]
    }

    private struct WordMetrics {
        let fontPointSize: CGFloat
        let onWord: String
        let offWord: String
        let onSize: NSSize
        let offSize: NSSize
        let maxWidth: CGFloat
    }

    private struct CheckKey: Equatable {
        let side: CGFloat
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
    }

    private var cachedWordMetrics: WordMetrics?
    private var cachedCheck: (key: CheckKey, image: NSImage)?
    private(set) var cachedPillPath: (rect: NSRect, radius: CGFloat, path: CGPath)?

    private func wordMetrics() -> WordMetrics {
        let font = Typography.caption
        let onWord = PaletteStrings.on
        let offWord = PaletteStrings.off
        if let cached = cachedWordMetrics,
           cached.fontPointSize == font.pointSize,
           cached.onWord == onWord,
           cached.offWord == offWord {
            return cached
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let onSize = (onWord as NSString).size(withAttributes: attributes)
        let offSize = (offWord as NSString).size(withAttributes: attributes)
        let built = WordMetrics(
            fontPointSize: font.pointSize,
            onWord: onWord,
            offWord: offWord,
            onSize: onSize,
            offSize: offSize,
            maxWidth: ceil(max(onSize.width, offSize.width))
        )
        cachedWordMetrics = built
        return built
    }

    /// The wider of "On" and "Off", so a row's layout never moves when the state changes.
    private var wordWidth: CGFloat { wordMetrics().maxWidth }

    override var intrinsicContentSize: NSSize {
        let height = PaletteLayout.keycapSize
        switch style {
        case .stateWord, .stateWordStrongOff: return NSSize(width: wordWidth, height: height)
        case .stateWordDot: return NSSize(width: dotSide + Metrics.space2 + wordWidth, height: height)
        case .wordPill: return NSSize(width: wordWidth + Metrics.space3 * 2, height: height)
        case .trailingCheck: return NSSize(width: Metrics.iconSize, height: height)
        case .leadingCheck, .titleSuffix, .none: return .zero
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            switch style {
            case .stateWord, .stateWordStrongOff:
                drawWord(rightAt: bounds.maxX)
            case .stateWordDot:
                drawDot()
                drawWord(rightAt: bounds.maxX)
            case .wordPill:
                drawPill()
            case .trailingCheck:
                drawCheck()
            case .leadingCheck, .titleSuffix, .none:
                break
            }
        }
    }

    /// theme-scoped. A dot filled with the lit ink while on, an outline in the tertiary ink while off.
    private func drawDot() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let side = dotSide
        let rect = NSRect(x: bounds.minX, y: (bounds.height - side) / 2, width: side, height: side)
        if isOn {
            ctx.setFillColor(Palette.litGlyph.cgColor)
            ctx.fillEllipse(in: rect)
        } else {
            ctx.setStrokeColor(Palette.textTertiary.cgColor)
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))
        }
    }

    /// theme-scoped. The state word, right-aligned at `right`.
    private func drawWord(rightAt right: CGFloat) {
        let attributes = wordAttributes(on: isOn)
        let metrics = wordMetrics()
        let size = isOn ? metrics.onSize : metrics.offSize
        (word as NSString).draw(at: NSPoint(x: right - size.width, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }

    /// theme-scoped. An accent pill reading "On", or a gray pill reading "Off".
    private func drawPill() {
        let height = PaletteLayout.keycapSize
        let rect = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        // A fill, not a lit glyph: the word on it takes the accent's own ink (`onAccent`).
        if let ctx = NSGraphicsContext.current?.cgContext, rect.width > 0, rect.height > 0 {
            if isOn { ctx.setFillColor(Palette.accentFill.cgColor) } else { ctx.setFillColor(Palette.hoverFill.cgColor) }
            let radius = max(0, min(height / 2, min(rect.width, rect.height) / 2))
            if radius > 0 {
                if cachedPillPath?.rect != rect || cachedPillPath?.radius != radius {
                    cachedPillPath = (rect, radius, CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                }
                if let path = cachedPillPath?.path { ctx.addPath(path); ctx.fillPath() }
            } else {
                ctx.fill(rect)
            }
        }
        let ink = isOn ? Palette.onAccent : Palette.textTertiary
        let attributes: [NSAttributedString.Key: Any] = [.font: Typography.caption, .foregroundColor: ink]
        let metrics = wordMetrics()
        let size = isOn ? metrics.onSize : metrics.offSize
        (word as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    func checkImage(for ink: NSColor, side: CGFloat) -> NSImage? {
        let key: CheckKey? = ink.usingColorSpace(.sRGB).map { srgb in
            CheckKey(
                side: side,
                red: srgb.redComponent,
                green: srgb.greenComponent,
                blue: srgb.blueComponent,
                alpha: srgb.alphaComponent
            )
        }
        if let key, let cachedCheck, cachedCheck.key == key {
            return cachedCheck.image
        }
        guard let image = PaletteText.symbol("checkmark", size: side)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [ink])) else { return nil }
        if let key {
            cachedCheck = (key, image)
        }
        return image
    }

    /// theme-scoped. A checkmark while on, in the primary text color.
    private func drawCheck() {
        let side = Metrics.iconSize
        guard isOn, let image = checkImage(for: Palette.textPrimary, side: side) else { return }
        image.draw(in: NSRect(x: bounds.maxX - side, y: (bounds.height - side) / 2, width: side, height: side))
    }
}
