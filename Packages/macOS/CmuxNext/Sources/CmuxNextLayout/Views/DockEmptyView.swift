public import AppKit
import CmuxNextDesign

/// The empty Dock page (Austin 2026-12-10): what a dock with no tab shows, a fresh ⌥⌘B dock with nothing to restore
/// or one whose last tab closed. It says what the Dock is and offers a first tab: New Chat (the composer, also Return)
/// or New Terminal. One quiet color throughout: no accent, no default-button blue (Austin: "more monotone"). The dock
/// never closes by itself; the line under the buttons says which keys hide it.
@MainActor
public final class DockEmptyView: NSView {
    /// A first tab: New Chat (false; also Return) opens the composer, New Terminal (true) a terminal.
    public var onNew: ((_ terminal: Bool) -> Void)?
    /// The Toggle Right Dock shortcut as the menu shows it (⌥⌘B by default); nil hides the line.
    public var hideShortcut: String? {
        didSet {
            guard hideShortcut != oldValue else { return }
            hintLabel.stringValue = hideShortcut.map(LayoutStrings.dockEmptyHideHint) ?? ""
            hintLabel.isHidden = hideShortcut == nil
        }
    }

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: LayoutStrings.dockEmptyTitle)
    private let subtitleLabel = NSTextField(wrappingLabelWithString: LayoutStrings.dockEmptyExplainer)
    private let hintLabel = NSTextField(labelWithString: "")
    private lazy var chatButton = Self.button(LayoutStrings.dockEmptyNewChat, symbol: "bubble.left", action: #selector(newChat), target: self)
    private lazy var terminalButton = Self.button(LayoutStrings.dockEmptyNewTerminal, symbol: "terminal", action: #selector(newTerminal), target: self)

    public init(onNew: ((_ terminal: Bool) -> Void)? = nil) {
        self.onNew = onNew
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("cmux.dock.empty")
        setAccessibilityIdentifier("cmux.dock.empty")
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public var acceptsFirstResponder: Bool { true }

    private func build() {
        iconView.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        titleLabel.font = Typography.bodyEmphasized
        titleLabel.alignment = .center
        subtitleLabel.font = Typography.body
        subtitleLabel.alignment = .center
        subtitleLabel.preferredMaxLayoutWidth = 280
        hintLabel.font = Typography.caption
        hintLabel.alignment = .center
        hintLabel.isHidden = true

        let starts = NSStackView(views: [chatButton, terminalButton])
        starts.orientation = .vertical
        starts.spacing = Metrics.space3
        starts.alignment = .centerX
        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel, starts, hintLabel])
        stack.orientation = .vertical
        stack.spacing = Metrics.space4
        stack.alignment = .centerX
        stack.setCustomSpacing(Metrics.space6, after: subtitleLabel)
        stack.setCustomSpacing(Metrics.space6, after: starts)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Metrics.space6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space6),
            chatButton.widthAnchor.constraint(equalTo: terminalButton.widthAnchor),
            chatButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
        ])
        applyColors()
    }

    private static func button(_ title: String, symbol: String, action: Selector, target: AnyObject) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.keyEquivalent = "" // never the default button: no accent fill
        return button
    }

    /// The subtitle wraps to the dock's width (at most 280 pt), so a narrow dock keeps it whole.
    override public func layout() {
        let width = min(280, max(0, bounds.width - 2 * Metrics.space6))
        if subtitleLabel.preferredMaxLayoutWidth != width { subtitleLabel.preferredMaxLayoutWidth = width }
        super.layout()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Colors resolve in this view's theme scope (its workspace's theme), and again when the theme or window changes.
    private func applyColors() {
        performWithTheme {
            let tone = Palette.textSecondary
            for label in [titleLabel, subtitleLabel, hintLabel] { label.textColor = tone }
            iconView.contentTintColor = tone
            for button in [chatButton, terminalButton] {
                button.contentTintColor = tone
                button.attributedTitle = NSAttributedString(string: button.title, attributes: [.foregroundColor: tone, .font: Typography.body])
            }
        }
    }

    @objc private func newChat() { onNew?(false) }
    @objc private func newTerminal() { onNew?(true) }

    /// Return opens New Chat also when no button has the keys (the page itself is first responder).
    override public func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76 { return newChat() }
        super.keyDown(with: event)
    }
}
