public import AppKit
public import CmuxNextCompat
public import CmuxNextDesign

/// A tab of another of the person's Macs that starts nothing there by being shown: it says why it waits, shows the
/// saved screen when that Mac sent one, and its button is the person's action.
public final class MachineWaitsView: NSView, PaneCommitMotionPicture {
    private let message = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    private let screen = NSTextField(labelWithString: "")
    private let button: NSButton?
    private let action: @MainActor () -> Void
    /// Whether it was in a window: shown again later, the tab is judged anew.
    public private(set) var wasShown = false
    /// Follows the tab while the view lives.
    public var follows: OwnedTask?

    /// `button`: the button's title; nil: that Mac offers no such action.
    public init(message: String, detail: String?, button title: String?, action: @escaping @MainActor () -> Void) {
        button = title.map { NSButton(title: $0, target: nil, action: nil) }
        self.action = action
        super.init(frame: .zero)
        wantsLayer = true
        self.message.stringValue = message
        self.message.font = Typography.system(.default, size: TypeScale.body, weight: TypeScale.emphasis)
        self.message.lineBreakMode = .byTruncatingTail
        self.detail.font = Typography.system(.default, size: TypeScale.body)
        self.detail.lineBreakMode = .byTruncatingTail
        screen.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        screen.isSelectable = true
        screen.lineBreakMode = .byClipping
        screen.maximumNumberOfLines = 0
        button?.bezelStyle = .rounded
        button?.target = self
        button?.action = #selector(press)
        let stack = NSStackView(views: [screen, self.message, self.detail] + (button.map { [$0] } ?? []))
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        screen.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
        show(detail: detail, screen: nil)
        setAccessibilityElement(false)
        applyColors()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    /// The line under the message, and the saved screen's rows.
    public func show(detail text: String?, screen rows: String?) {
        (detail.stringValue, detail.isHidden) = (text ?? "", text == nil)
        (screen.stringValue, screen.isHidden) = (rows ?? "", rows == nil)
    }

    /// The button (tests press it too).
    @objc public func press() { action() }
    /// What it says, with the saved screen (tests).
    public var text: String { [screen.isHidden ? nil : screen.stringValue, message.stringValue, detail.isHidden ? nil : detail.stringValue].compactMap { $0 }.joined(separator: "\n") }
    public var buttonTitle: String? { button?.title }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { wasShown = true }
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            message.textColor = Palette.textSecondary
            (detail.textColor, screen.textColor) = (Palette.textTertiary, Palette.textTertiary)
        }
    }
}
