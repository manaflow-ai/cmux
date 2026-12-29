import AppKit
import CmuxNextCompat

/// The row a ``GlassMenuStepperItem`` draws in a ``GlassMenu``: its icon and title on the menu's
/// leading columns, then Helium-style trailing controls: standalone `[ − ]`, bare centered monospaced
/// value (clicking resets), standalone `[ + ]`, a crisp vertical divider, and a trailing action button
/// (`[ ⛶ ]` Full Screen when ``GlassMenuStepperItem/trailingAction`` is set, else `[ ↺ ]` reset).
/// Zoom buttons run their items and leave the menu open; ``trailingAction`` closes the menu first.
@MainActor
final class GlassMenuStepperRowView: PopupRowView {
    let item: GlassMenuStepperItem
    let minus: GlassMenuStepperButton
    let plus: GlassMenuStepperButton
    /// The button that runs `item.reset` (Actual Size): the clickable centered value when
    /// `item.trailingAction` is set, or the trailing `↺` button otherwise.
    let resetButton: GlassMenuStepperButton
    /// The trailing action button (`[ ⛶ ]` Full Screen) when `item.trailingAction` is present.
    let trailingActionButton: GlassMenuStepperButton?
    let divider: NSView
    let valueLabel: ThemedLabel
    /// The value changed after the row first showed it (a press, a key, the page's zoom settling): the
    /// list announces it, so VoiceOver says the new zoom.
    var onNewValue: (String) -> Void = { _ in }
    /// Runs an item (such as Full Screen) after closing the menu chain.
    var onCloseAndRun: (NSMenuItem) -> Void = { _ in }
    private var configuredAccessibilityValue: String?
    private var hasConfiguredAccessibility = false
    var onRefreshWrite: (@MainActor () -> Void)?
    var onDividerUpdateLayer: (@MainActor () -> Void)? {
        didSet { (divider as? GlassMenuStepperDivider)?.onUpdateLayer = onDividerUpdateLayer }
    }

    init(_ item: GlassMenuStepperItem, leading: NSView?, layout: Layout) {
        self.item = item
        // Locals: no stored property is read before super.init.
        let minus = GlassMenuStepperButton(symbol: "minus", label: item.decrement.title, shortcut: GlassMenuRow.shortcut(item.decrement))
        let plus = GlassMenuStepperButton(symbol: "plus", label: item.increment.title, shortcut: GlassMenuRow.shortcut(item.increment))
        let digits = Typography.system(.monospacedDigit, size: Typography.body.pointSize)
        let value = ThemedLabel(labelWithString: "")
        value.font = digits
        value.alignment = .center
        value.ink = .primary
        value.setAccessibilityElement(false)
        value.translatesAutoresizingMaskIntoConstraints = false
        let valueColumnWidth = Self.valueWidth(digits)

        let divider = GlassMenuStepperDivider()
        let reset: GlassMenuStepperButton
        let trailingActionButton: GlassMenuStepperButton?
        let centerView: NSView
        let rightButton: GlassMenuStepperButton
        if let trailingAction = item.trailingAction {
            let valueReset = GlassMenuStepperButton(valueLabel: value, width: valueColumnWidth,
                                                    label: item.reset.title, shortcut: GlassMenuRow.shortcut(item.reset))
            let fullScreen = GlassMenuStepperButton(symbol: "viewfinder", label: trailingAction.title,
                                                    shortcut: GlassMenuRow.shortcut(trailingAction))
            reset = valueReset
            trailingActionButton = fullScreen
            centerView = valueReset
            rightButton = fullScreen
        } else {
            value.widthAnchor.constraint(equalToConstant: valueColumnWidth).isActive = true
            let resetIcon = GlassMenuStepperButton(symbol: "arrow.counterclockwise", label: item.reset.title,
                                                   shortcut: GlassMenuRow.shortcut(item.reset))
            reset = resetIcon
            trailingActionButton = nil
            centerView = value
            rightButton = resetIcon
        }

        self.minus = minus
        self.plus = plus
        resetButton = reset
        self.trailingActionButton = trailingActionButton
        self.divider = divider
        valueLabel = value

        let stepperCluster = NSStackView(views: [minus, centerView, plus])
        stepperCluster.orientation = .horizontal
        stepperCluster.alignment = .centerY
        stepperCluster.spacing = 0

        let controls = NSStackView(views: [stepperCluster, divider, rightButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = Self.dividerSpacing

        super.init(leading: leading, title: item.title, trailing: controls, layout: layout)
        // One of the menu's items for VoiceOver ("Zoom, 100%"): the buttons are its children, the
        // value its value.
        setAccessibilityRole(.menuItem)
        minus.onPress = { [weak self] in self?.run(item.decrement) }
        plus.onPress = { [weak self] in self?.run(item.increment) }
        reset.onPress = { [weak self] in self?.run(item.reset) }
        if let trailingAction = item.trailingAction, let trailingActionButton {
            trailingActionButton.onPress = { [weak self] in self?.onCloseAndRun(trailingAction) }
        }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Gap on each side of the vertical divider between `[ + ]` and `[ ⛶ ]`.
    static let dividerSpacing: CGFloat = 10

    /// The value's column (points): centered between `[ − ]` and `[ + ]` with breathing room like Helium's 56 pt span.
    static func valueWidth(_ font: NSFont) -> CGFloat {
        max(54, (("500%" as NSString).size(withAttributes: [.font: font]).width + 16).rounded(.up))
    }

    /// Reads the value and which buttons can run.
    func refresh() {
        item.validate()
        let value = item.value()
        let shown = valueLabel.stringValue
        var mutated = false
        if shown != value {
            valueLabel.stringValue = value
            mutated = true
        }
        if !hasConfiguredAccessibility || configuredAccessibilityValue != value {
            hasConfiguredAccessibility = true
            configuredAccessibilityValue = value
            setAccessibilityValue(value)
            if item.trailingAction != nil { resetButton.setAccessibilityValue(value) }
            mutated = true
        }
        let minusEnabled = item.isEnabled(item.decrement)
        if minus.isEnabled != minusEnabled {
            minus.isEnabled = minusEnabled
            mutated = true
        }
        let plusEnabled = item.isEnabled(item.increment)
        if plus.isEnabled != plusEnabled {
            plus.isEnabled = plusEnabled
            mutated = true
        }
        let resetEnabled = item.isEnabled(item.reset)
        if resetButton.isEnabled != resetEnabled {
            resetButton.isEnabled = resetEnabled
            mutated = true
        }
        if let trailingAction = item.trailingAction, let trailingActionButton {
            let trailingEnabled = item.isEnabled(trailingAction)
            if trailingActionButton.isEnabled != trailingEnabled {
                trailingActionButton.isEnabled = trailingEnabled
                mutated = true
            }
        }
        if mutated { onRefreshWrite?() }
        if !shown.isEmpty, shown != value { onNewValue(value) }
    }

    /// Runs `part` with the menu open, then shows its result.
    @discardableResult
    func run(_ part: NSMenuItem) -> Bool {
        let ran = item.run(part)
        refresh()
        return ran
    }

    /// The keys on the highlighted row: Left −, Right +, Return or Enter reset. False for any other key.
    ///
    /// The press runs on the next pass of the run loop, after the key, as every row of a
    /// ``GlassMenu`` runs: a key in an open menu is a pick, like a click. Run inside the key, the
    /// App's action rows validate as disabled (its key router already handled that key, so a row's
    /// own shortcut may not fire for it): the zoom did not change and its buttons read dimmed.
    func handleKey(_ event: NSEvent) -> Bool {
        let part: NSMenuItem
        switch event.keyCode {
        case 123: part = item.decrement
        case 124: part = item.increment
        case 36, 76: part = item.reset
        default: return false
        }
        MainRunLoopBlock.perform { [weak self] in self?.run(part) }
        return true
    }

    /// A row-wide click (not on a button) runs nothing and flashes no press fill: the child buttons handle clicks directly.
    override func activate() {}
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

}

/// The vertical hairline separating `[ + ]` from the trailing action button on a stepper row.
@MainActor
private final class GlassMenuStepperDivider: NSView {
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

    private struct AppliedColorKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private var appliedColorKey: AppliedColorKey?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Metrics.lineWidth(1)),
            heightAnchor.constraint(equalToConstant: GlassMenuStepperButton.side),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let color = Palette.separator
            let key = ColorKey(color, in: effectiveAppearance).map { AppliedColorKey(color: $0, scale: scale) }
            if let key, appliedColorKey == key { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = color.cgColor
            }
            appliedColorKey = key
            onUpdateLayer?()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
