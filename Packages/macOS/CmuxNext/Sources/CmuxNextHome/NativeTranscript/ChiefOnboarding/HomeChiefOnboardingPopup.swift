import AppKit
import CmuxNextDesign

/// The lab's select (`.cmux-select`): a raised 25 point control with a 6 point radius, the picked item's title and
/// an up-down chevron 7 points from its end. A click opens its menu (section headers, Default, the models); a pick
/// reports the item's value (nil: Default).
final class HomeChiefOnboardingPopup: NSView {
    let label = ChromeLabel(labelWithString: "")
    let chevron = NSImageView()
    private var items: [HomeChiefOnboardingEngine.Item] = []
    private var selected: String?
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    private(set) var cachedTitleWidth: (text: String, font: NSFont?, width: CGFloat)?
    var onPick: (String?) -> Void = { _ in }
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.5; setAccessibilityEnabled(isEnabled) } }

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
        self.items = items
        self.selected = selected
        label.stringValue = title
        setAccessibilityValue(title)
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        label.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        chevron.symbolConfiguration = .init(pointSize: Self.chevronSide * scale * 0.8, weight: .semibold)
        layer?.cornerRadius = 6 * scale
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        layer?.backgroundColor = ink.raised.cgColor
        layer?.borderColor = ink.separatorStrong.cgColor
        layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        label.textColor = ink.text
        chevron.contentTintColor = ink.secondary
    }

    /// Its width for its title, at least the lab's 162 points.
    var fittingWidth: CGFloat {
        let text = label.stringValue
        let font = label.font
        let width: CGFloat
        if let cached = cachedTitleWidth, cached.text == text, cached.font == font {
            width = cached.width
        } else {
            width = ceil(label.attributedStringValue.size().width)
            cachedTitleWidth = (text, font, width)
        }
        return max(Self.minWidth * scale, width + (Self.leading + Self.trailing) * scale)
    }

    override func layout() {
        super.layout()
        let h = ceil(label.intrinsicContentSize.height), side = Self.chevronSide * scale
        let labelFrame = CGRect(x: Self.leading * scale - 2, y: (bounds.height - h) / 2,
                                width: max(0, bounds.width - (Self.leading + Self.trailing) * scale + 4), height: h)
        if label.frame != labelFrame { label.frame = labelFrame }
        let chevronFrame = CGRect(x: bounds.width - Self.chevronInset * scale - side, y: (bounds.height - side) / 2, width: side, height: side)
        if chevron.frame != chevronFrame { chevron.frame = chevronFrame }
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
