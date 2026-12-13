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
    /// Told when the notice comes into sight or leaves it: in a window that is not covered or minimized, and not
    /// hidden. A fronted machine's reconnect runs only while one of its notices is in sight (CmuxNextTabs' CloudFrontedReconnect).
    public var onSight: (@MainActor (Bool) -> Void)?
    private var inSight = false
    private var windowInSight = false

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
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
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
        // Its window's sight (covered, minimized), through the app's one occlusion observer; leaving the window is ours.
        addSubview(AutoRetrySightView { [weak self] visible in
            self?.windowInSight = visible
            self?.reportSight()
        })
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
        if window == nil { windowInSight = false }
        reportSight()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        reportSight()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        reportSight()
    }

    private func reportSight() {
        let visible = window != nil && windowInSight && !isHiddenOrHasHiddenAncestor
        guard visible != inSight else { return }
        inSight = visible
        onSight?(visible)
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
