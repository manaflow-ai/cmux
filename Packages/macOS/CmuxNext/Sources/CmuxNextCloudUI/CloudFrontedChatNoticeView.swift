public import AppKit
public import CmuxNextDesign

/// What a Mac tab fronting a Cloud chat shows when that Cloud chat's page is not available yet:
/// while connecting or resuming, when the machine is paused or disconnected, or when the machine
/// was deleted. Never leaves a blank pane.
@MainActor
public final class CloudFrontedChatNoticeView: NSView, PaneCommitMotionPicture {
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private let button = ThemedBezelButton()
    private var onAction: (() -> Void)?

    /// The glyph drawn (tests).
    public var glyph: NSImage? { icon.image }
    /// The text it shows.
    public var message: String { label.stringValue }
    /// The action button's title when shown, nil when hidden.
    public var actionTitle: String? { button.isHidden ? nil : button.title }

    public init(message: String, actionTitle: String? = nil, onAction: (() -> Void)? = nil) {
        self.onAction = onAction
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "cloud", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: NSFont.systemFontSize, weight: .regular))
        label.stringValue = message
        label.font = Typography.system(.default, size: TypeScale.body, weight: TypeScale.emphasis)
        label.lineBreakMode = .byTruncatingMiddle
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(actionPressed)
        if let actionTitle, onAction != nil {
            button.title = actionTitle
            button.isHidden = false
        } else {
            button.isHidden = true
        }
        let stack = NSStackView(views: [icon, label, button])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(message)
        applyColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            icon.contentTintColor = Palette.textTertiary
            label.textColor = Palette.textSecondary
        }
    }

    /// Invokes the action button handler (tests).
    public func triggerAction() { onAction?() }

    @objc private func actionPressed() { onAction?() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
