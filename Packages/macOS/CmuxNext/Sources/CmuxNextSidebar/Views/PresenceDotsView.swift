import AppKit
import CmuxNextDesign
import QuartzCore

/// The agents acting in a workspace (cx-gg84): one round dot per agent in its
/// presence color (`AgentPresenceColor`), up to `maxDots`, then a `+n` count.
/// The tooltip lists each agent and what it touches.
final class PresenceDotsView: NSView {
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
        let shown: Int
        let dotSize: CGFloat
        let spacing: CGFloat
        let overflowHidden: Bool
        let overflowSize: CGSize
    }

    private struct ThemeKey: Equatable {
        let dotColors: [ColorKey]
        let overflowColor: ColorKey
        let scale: CGFloat
    }

    static let maxDots = 3
    private(set) var presence: [SidebarPresence] = []
    private var dots: [CALayer] = []
    private let overflow = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    private var hasConfigured = false
    private var cachedOverflowSize: (text: String, font: NSFont?, size: CGSize)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    var measureOverflowSize: @MainActor (ChromeLabel) -> CGSize = { $0.naturalSize }
    var onConfigure: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        overflow.isHidden = true
        addSubview(overflow)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    func configure(_ presence: [SidebarPresence]) {
        let subtitleFont = SidebarStyle.subtitleFont
        if hasConfigured, self.presence == presence, overflow.font == subtitleFont { return }
        hasConfigured = true
        self.presence = presence
        let nextHidden = presence.isEmpty
        if isHidden != nextHidden { isHidden = nextHidden }
        let shown = min(presence.count, Self.maxDots)
        while dots.count < shown {
            let dot = CALayer()
            layer?.addSublayer(dot)
            dots.append(dot)
        }
        for (index, dot) in dots.enumerated() {
            let dotHidden = index >= shown
            if dot.isHidden != dotHidden { dot.isHidden = dotHidden }
        }
        let nextOverflow = presence.count > shown ? Strings.presenceOverflow(presence.count - shown) : ""
        let textChanged = overflow.stringValue != nextOverflow
        let fontChanged = overflow.font != subtitleFont
        if fontChanged { overflow.setFont(subtitleFont) }
        if textChanged { overflow.setString(nextOverflow) }
        if textChanged || fontChanged { cachedOverflowSize = nil }
        let overflowHidden = nextOverflow.isEmpty
        if overflow.isHidden != overflowHidden { overflow.isHidden = overflowHidden }
        appliedLayoutKey = nil
        appliedThemeKey = nil
        onConfigure?()
        // No tooltip: the dots sit on a workspace row, whose hover card names each agent and what it does (a1315's
        // cut 3: rows carry no tooltips).
        needsLayout = true
        needsDisplay = true
    }

    private func resolvedOverflowSize() -> CGSize {
        let text = overflow.stringValue
        let font = overflow.font
        if let cached = cachedOverflowSize, cached.text == text, cached.font == font {
            return cached.size
        }
        let size = measureOverflowSize(overflow)
        cachedOverflowSize = (text, font, size)
        return size
    }

    /// The width the dots and the count take.
    var preferredWidth: CGFloat {
        let shown = min(presence.count, Self.maxDots)
        guard shown > 0 else { return 0 }
        let d = SidebarStyle.dotSize
        let dotsWidth = CGFloat(shown) * d + CGFloat(shown - 1) * Metrics.space1
        // The count's frame holds its text and padding (`naturalSize`): the text alone clipped it.
        return overflow.isHidden ? dotsWidth : dotsWidth + Metrics.space1 + ceil(resolvedOverflowSize().width)
    }

    override func layout() {
        super.layout()
        let shown = min(presence.count, Self.maxDots)
        let d = SidebarStyle.dotSize
        let spacing = Metrics.space1
        let overflowSize = overflow.isHidden ? .zero : resolvedOverflowSize()
        let key = LayoutKey(size: bounds.size, shown: shown, dotSize: d, spacing: spacing,
                            overflowHidden: overflow.isHidden, overflowSize: overflowSize)
        if appliedLayoutKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var x: CGFloat = 0
        for dot in dots where !dot.isHidden {
            // Width equals height and the radius is half of it: a true circle.
            let dotFrame = CGRect(x: x, y: (bounds.height - d) / 2, width: d, height: d)
            if dot.frame != dotFrame { dot.frame = dotFrame }
            if dot.cornerRadius != d / 2 { dot.cornerRadius = d / 2 }
            x += d + spacing
        }
        if !overflow.isHidden {
            let nextFrame = NSRect(x: x, y: (bounds.height - ceil(overflowSize.height)) / 2,
                                   width: ceil(overflowSize.width), height: ceil(overflowSize.height))
            if overflow.frame != nextFrame { overflow.frame = nextFrame }
        }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let dotNSColors = presence.prefix(Self.maxDots).map { AgentPresenceColor(key: $0.id).color }
            let overflowColor = Palette.textTertiary
            let dotKeys = dotNSColors.compactMap(ColorKey.init)
            let key: ThemeKey?
            if dotKeys.count == dotNSColors.count, let overflowKey = ColorKey(overflowColor) {
                key = ThemeKey(dotColors: dotKeys, overflowColor: overflowKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            for (dot, color) in zip(dots, dotNSColors) {
                dot.backgroundColor = color.cgColor
            }
            overflow.setColor(overflowColor)
            appliedThemeKey = key
            onUpdateLayer?()
        }
    }
}
