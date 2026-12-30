import AppKit
import CmuxNextDesign

/// A notice card's switch action (``SidebarNoticeCard/Action/isSwitch``): its title, then a mini switch, sized to
/// fit on the card's button row (the Tidy Up card's "Always", Lawrence 18515, gallery pick T3). Flipping it runs
/// `onFlip`; the card sends the action.
final class SidebarCardSwitch: NSView {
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
        let spacing: CGFloat
        let controlSize: NSSize
        let labelHeight: CGFloat
    }

    private let label = ChromeLabel(labelWithString: "")
    private let control = NSSwitch()
    /// Runs when the person flips the switch.
    var onFlip: (() -> Void)?
    private var hasConfigured = false
    private var appliedTitle = ""
    private var appliedIdentifier: String?
    private var cachedTitleTextWidth: (text: String, font: NSFont, width: CGFloat)?
    private var cachedLabelHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var cachedControlSize: NSSize?
    private var appliedLayoutKey: LayoutKey?
    private var appliedTextColorKey: ColorKey?
    var measureTitleTextWidth: @MainActor (String, NSFont) -> CGFloat = { text, font in
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var measureControlSize: @MainActor (NSSwitch) -> NSSize = { $0.fittingSize }
    var onConfigure: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    init() {
        super.init(frame: .zero)
        control.controlSize = .mini
        control.target = self
        control.action = #selector(flipped)
        label.font = Typography.cardBody
        label.lineBreakMode = .byClipping
        addSubview(label)
        addSubview(control)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }

    /// The switch's title.
    var title: String { label.stringValue }
    /// Whether the switch is on.
    var isOn: Bool { control.state == .on }

    /// Shows `title`, off; `identifier` names the switch for UI tests.
    func configure(title: String, identifier: String?) {
        let font = Typography.cardBody
        if hasConfigured, appliedTitle == title, appliedIdentifier == identifier, control.state == .off, label.font == font {
            return
        }
        hasConfigured = true
        appliedTitle = title
        appliedIdentifier = identifier
        if label.font != font {
            label.font = font
            cachedTitleTextWidth = nil
            cachedLabelHeight = nil
        }
        if label.stringValue != title {
            label.stringValue = title
            cachedTitleTextWidth = nil
            cachedLabelHeight = nil
        }
        if control.state != .off { control.state = .off }
        control.setAccessibilityLabel(title)
        control.setAccessibilityIdentifier(identifier)
        appliedLayoutKey = nil
        onConfigure?()
        needsLayout = true
    }

    /// Flips the switch as a click does (VoiceOver and tests).
    func flip() {
        control.state = isOn ? .off : .on
        flipped()
    }

    @objc private func flipped() { onFlip?() }

    private func resolvedControlSize() -> NSSize {
        if let cached = cachedControlSize { return cached }
        let size = measureControlSize(control)
        cachedControlSize = size
        return size
    }

    private func resolvedLabelHeight() -> CGFloat {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedLabelHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureLabelHeight(label)
        cachedLabelHeight = (text, font, height)
        return height
    }

    /// The title's width in its font, plus a point each side so it never truncates.
    private var titleWidth: CGFloat {
        let text = label.stringValue
        let font = label.font ?? Typography.cardBody
        if let cached = cachedTitleTextWidth, cached.text == text, cached.font == font { return cached.width + 2 }
        let measured = measureTitleTextWidth(text, font)
        cachedTitleTextWidth = (text, font, measured)
        return measured + 2
    }

    override var fittingSize: NSSize {
        let s = resolvedControlSize()
        return NSSize(width: titleWidth + Metrics.space1 + s.width, height: max(s.height, resolvedLabelHeight()))
    }

    override func layout() {
        super.layout()
        let b = bounds, s = resolvedControlSize(), h = resolvedLabelHeight(), spacing = Metrics.space1
        let key = LayoutKey(size: b.size, spacing: spacing, controlSize: s, labelHeight: h)
        if appliedLayoutKey == key { return }
        // Never left of its own frame: the card gives the switch its whole width or hides it.
        let controlFrame = NSRect(x: max(0, b.width - s.width), y: (b.height - s.height) / 2, width: s.width, height: s.height)
        if control.frame != controlFrame { control.frame = controlFrame }
        let labelFrame = NSRect(x: 0, y: (b.height - h) / 2, width: max(0, controlFrame.minX - spacing), height: h)
        if label.frame != labelFrame { label.frame = labelFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    /// Recolors the title for the current theme.
    func applyColors() {
        performWithTheme {
            let color = Palette.textSecondary
            let key = ColorKey(color)
            if let key, appliedTextColorKey == key { return }
            label.textColor = color
            appliedTextColorKey = key
            onApplyColors?()
        }
    }
}
