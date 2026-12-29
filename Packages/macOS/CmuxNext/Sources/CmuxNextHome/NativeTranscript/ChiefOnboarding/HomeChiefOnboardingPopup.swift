import AppKit
import CmuxNextDesign

/// The lab's select (`.cmux-select`): a raised 25 point control with a 6 point radius, the picked item's title and
/// an up-down chevron 7 points from its end. A click opens its menu (section headers, Default, the models); a pick
/// reports the item's value (nil: Default).
final class HomeChiefOnboardingPopup: NSView {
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

    private struct AppliedInkKey: Equatable {
        let raised: ColorKey
        let separatorStrong: ColorKey
        let text: ColorKey
        let secondary: ColorKey
        let borderWidth: CGFloat
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let scale: CGFloat
        let labelHeight: CGFloat
    }

    let label = ChromeLabel(labelWithString: "")
    let chevron = NSImageView()
    private var items: [HomeChiefOnboardingEngine.Item] = []
    private var selected: String?
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    private var hasShown = false
    private var appliedInkKey: AppliedInkKey?
    private(set) var cachedTitleWidth: (text: String, font: NSFont?, width: CGFloat)?
    private var cachedLabelHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    var measureTitleWidth: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.attributedStringValue.size().width) }
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { ceil($0.intrinsicContentSize.height) }
    var onShowWrite: (@MainActor () -> Void)?
    var onApplyScale: (@MainActor () -> Void)?
    var onApplyInk: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?
    var onPick: (String?) -> Void = { _ in }
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            alphaValue = isEnabled ? 1 : 0.5
            setAccessibilityEnabled(isEnabled)
        }
    }

    static let height: CGFloat = 25
    static let minWidth: CGFloat = 162
    static let leading: CGFloat = 9
    static let trailing: CGFloat = 24
    static let chevronInset: CGFloat = 7
    static let chevronSide: CGFloat = 11

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        chevron.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        chevron.imageScaling = .scaleProportionallyDown
        chevron.setAccessibilityElement(false)
        addSubview(label)
        addSubview(chevron)
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func show(items: [HomeChiefOnboardingEngine.Item], selected: String?, title: String) {
        if hasShown, self.items == items, self.selected == selected, label.stringValue == title { return }
        hasShown = true
        self.items = items
        self.selected = selected
        if label.stringValue != title {
            label.stringValue = title
            cachedTitleWidth = nil
            cachedLabelHeight = nil
            appliedLayoutKey = nil
        }
        setAccessibilityValue(title)
        onShowWrite?()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        label.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        chevron.symbolConfiguration = .init(pointSize: Self.chevronSide * scale * 0.8, weight: .semibold)
        let radius = 6 * scale
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        cachedTitleWidth = nil
        cachedLabelHeight = nil
        appliedLayoutKey = nil
        onApplyScale?()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        let borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        let key: AppliedInkKey?
        if let raisedKey = ColorKey(ink.raised),
           let separatorKey = ColorKey(ink.separatorStrong),
           let textKey = ColorKey(ink.text),
           let secondaryKey = ColorKey(ink.secondary) {
            key = AppliedInkKey(raised: raisedKey, separatorStrong: separatorKey, text: textKey,
                                secondary: secondaryKey, borderWidth: borderWidth)
        } else {
            key = nil
        }
        if let key, appliedInkKey == key { return }
        layer?.backgroundColor = ink.raised.cgColor
        layer?.borderColor = ink.separatorStrong.cgColor
        if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
        label.textColor = ink.text
        chevron.contentTintColor = ink.secondary
        appliedInkKey = key
        onApplyInk?()
    }

    private func resolvedTitleWidth() -> CGFloat {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedTitleWidth, cached.text == text, cached.font == font { return cached.width }
        let width = measureTitleWidth(label)
        cachedTitleWidth = (text, font, width)
        return width
    }

    private func resolvedLabelHeight() -> CGFloat {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedLabelHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureLabelHeight(label)
        cachedLabelHeight = (text, font, height)
        return height
    }

    /// Its width for its title, at least the lab's 162 points.
    var fittingWidth: CGFloat {
        max(Self.minWidth * scale, resolvedTitleWidth() + (Self.leading + Self.trailing) * scale)
    }

    override func layout() {
        super.layout()
        let h = resolvedLabelHeight()
        let key = LayoutKey(size: bounds.size, scale: scale, labelHeight: h)
        if appliedLayoutKey == key { return }
        let side = Self.chevronSide * scale
        let labelFrame = CGRect(x: Self.leading * scale - 2, y: (bounds.height - h) / 2,
                                width: max(0, bounds.width - (Self.leading + Self.trailing) * scale + 4), height: h)
        if label.frame != labelFrame { label.frame = labelFrame }
        let chevronFrame = CGRect(x: bounds.width - Self.chevronInset * scale - side, y: (bounds.height - side) / 2,
                                  width: side, height: side)
        if chevron.frame != chevronFrame { chevron.frame = chevronFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        openMenu()
    }

    private func openMenu() {
        let menu = NSMenu()
        var chosen: NSMenuItem?
        for item in items {
            if item.isHeader {
                menu.addItem(.sectionHeader(title: item.title))
                continue
            }
            let entry = NSMenuItem(title: item.title, action: #selector(picked(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item.value
            if item.value == selected, chosen == nil { entry.state = .on; chosen = entry }
            menu.addItem(entry)
        }
        menu.popUp(positioning: chosen, at: CGPoint(x: 0, y: bounds.height), in: self)
    }

    @objc private func picked(_ sender: NSMenuItem) {
        onPick(sender.representedObject as? String)
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let radius = max(0, min(6 * scale, min(bounds.width, bounds.height) / 2))
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(bounds)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49, 76, 125: if isEnabled { openMenu() } // Return, Space, keypad Enter, Down
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        openMenu()
        return true
    }
}
