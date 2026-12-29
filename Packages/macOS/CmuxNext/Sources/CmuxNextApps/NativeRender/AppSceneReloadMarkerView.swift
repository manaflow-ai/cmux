import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The line under a kept view whose app's last save did not load (``AppSceneModel/reloadFailure``):
/// a small warning glyph, "Not reloaded" and the `file:line` the error names, in caption type. The
/// view above it keeps drawing the script that last loaded; the whole reason is the tooltip and the
/// accessibility label, so the line stays one row high whatever the error says.
final class AppSceneReloadMarkerView: NSView {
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

    private struct LayoutKey: Equatable {
        let size: CGSize
        let side: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space4: CGFloat
        let labelSize: CGSize
    }

    private struct ThemeKey: Equatable {
        let attention: ColorKey
        let secondary: ColorKey
        let tertiary: ColorKey
        let scale: CGFloat
    }

    private let glyph = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private let location = ChromeLabel(labelWithString: "")
    private var side: CGFloat { Metrics.smallIconSize }
    private var appliedReason: String?
    private var cachedLabelSize: (text: String, font: NSFont?, size: CGSize)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    var measureLabelSize: @MainActor (ChromeLabel) -> CGSize = { $0.size(forWidth: .greatestFiniteMagnitude) }
    var onShowWrite: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        glyph.imageScaling = .scaleProportionallyDown
        glyph.image = NSImage.icon(symbol: "exclamationmark.triangle.fill", size: side)
        label.font = Typography.caption
        label.stringValue = AppsStrings.reloadFailed
        location.font = Typography.system(.monospaced, size: Typography.caption.pointSize)
        for view in [glyph, label, location] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `reason` (the supervisor's init error).
    func show(_ reason: String) {
        guard appliedReason != reason else { return }
        appliedReason = reason
        let copy = AppFailureCopy(reason: reason)
        let nextPlace = copy.place ?? ""
        if location.stringValue != nextPlace { location.stringValue = nextPlace }
        let placeHidden = copy.place == nil
        if location.isHidden != placeHidden { location.isHidden = placeHidden }
        let said = copy.location ?? copy.title
        let spoken = [AppsStrings.reloadFailed, copy.place, said].compactMap { $0 }.joined(separator: ", ")
        themedToolTip = said
        setAccessibilityLabel(spoken)
        onShowWrite?()
        needsLayout = true
        needsDisplay = true
    }

    private func resolvedLabelSize() -> CGSize {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedLabelSize, cached.text == text, cached.font == font {
            return cached.size
        }
        let size = measureLabelSize(label)
        cachedLabelSize = (text, font, size)
        return size
    }

    /// One caption line with its padding above.
    var height: CGFloat { ceil(max(side, resolvedLabelSize().height)) + Metrics.space1 + Metrics.space2 }

    override func layout() {
        super.layout()
        let iconSide = side
        let space1 = Metrics.space1
        let space2 = Metrics.space2
        let space4 = Metrics.space4
        let labelSize = resolvedLabelSize()
        let key = LayoutKey(size: bounds.size, side: iconSide, space1: space1, space2: space2,
                            space4: space4, labelSize: labelSize)
        if appliedLayoutKey == key { return }
        let lineHeight = ceil(max(iconSide, labelSize.height))
        let top = space1
        var x = space4
        let glyphFrame = CGRect(x: x, y: top + (lineHeight - iconSide) / 2, width: iconSide, height: iconSide).integral
        if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
        x = glyphFrame.maxX + space1
        let labelWidth = ceil(labelSize.width)
        let labelFrame = CGRect(x: x, y: top, width: min(labelWidth, max(0, bounds.width - x)), height: lineHeight)
        if label.frame != labelFrame { label.frame = labelFrame }
        x = labelFrame.maxX + space1
        let locationFrame = CGRect(x: x, y: top, width: max(0, bounds.width - x - space4), height: lineHeight)
        if location.frame != locationFrame { location.frame = locationFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let attention = Palette.attention
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let key: ThemeKey?
            if let attentionKey = ColorKey(attention),
               let secondaryKey = ColorKey(secondary),
               let tertiaryKey = ColorKey(tertiary) {
                key = ThemeKey(attention: attentionKey, secondary: secondaryKey, tertiary: tertiaryKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            glyph.contentTintColor = attention
            label.textColor = secondary
            location.textColor = tertiary
            appliedThemeKey = key
            onUpdateLayer?()
        }
    }

    nonisolated override var wantsUpdateLayer: Bool { true }
}
