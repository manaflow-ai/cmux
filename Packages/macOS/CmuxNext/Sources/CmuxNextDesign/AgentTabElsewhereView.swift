public import AppKit
import CmuxNextIcons

/// What an agent chat tab shows on a Mac that does not run its session: the session lives in
/// another Mac's acpmux, and only that Mac attaches to it ("This chat runs on <machine>").
public final class AgentTabElsewhereView: NSView, PaneCommitMotionPicture {
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")

    /// The glyph drawn (tests).
    public var glyph: NSImage? { icon.image }

    /// `message` says where the chat runs (the app's strings).
    public init(message: String) {
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = NSImage.icon(.machineMac, size: .iconRowSize(forLabelPointSize: NSFont.systemFontSize))
        label.stringValue = message
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: TypeScale.emphasis)
        label.lineBreakMode = .byTruncatingMiddle
        let stack = NSStackView(views: [icon, label])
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
        setAccessibilityLabel(label.stringValue)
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

    /// Colors resolve in this view's theme scope (its workspace's theme).
    private func applyColors() {
        performWithTheme {
            icon.contentTintColor = Palette.textTertiary
            label.textColor = Palette.textSecondary
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    /// The text it shows.
    public var message: String { label.stringValue }
}
