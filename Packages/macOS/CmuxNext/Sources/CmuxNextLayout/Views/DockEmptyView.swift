public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The empty Dock page (Austin 2026-12-10): what a dock with no tab shows, a fresh ⌥⌘B dock with nothing to restore
/// or one whose last tab closed. It says what the Dock is and offers a first tab: New Chat (the composer, also Return),
/// New Terminal, or, with a Chief set up, Open Chief (the Chief as an ordinary tab, Austin 2026-12-15). One quiet color throughout: no accent, no default-button blue (Austin: "more monotone"). The dock
/// never closes by itself; the line under the buttons says which keys hide it.
@MainActor
public final class DockEmptyView: NSView {
    /// The page's choices of a first tab.
    public enum Choice: Sendable, Equatable {
        /// New Chat (also Return): the composer.
        case chat
        /// New Terminal: a terminal.
        case terminal
        /// Open Chief: the Chief's conversation as a tab (``opensChief``).
        case chief
    }

    /// A first tab, the choice the person made.
    public var onNew: ((Choice) -> Void)?
    /// Whether the page offers Open Chief: a Chief is set up and the dock's daemon can show it.
    public var opensChief = false { didSet { chiefButton.isHidden = !opensChief; needsLayout = true } }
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
    private lazy var starts = NSStackView(views: [chatButton, terminalButton, chiefButton])
    private lazy var chatButton = Self.button(LayoutStrings.dockEmptyNewChat, icon: .agentChat, action: #selector(newChat), target: self)
    private lazy var terminalButton = Self.button(LayoutStrings.dockEmptyNewTerminal, icon: .tabTerminal, action: #selector(newTerminal), target: self)
    private lazy var chiefButton = Self.button(LayoutStrings.dockEmptyOpenChief, icon: .agentChief, action: #selector(openChief), target: self)

    public init(onNew: ((Choice) -> Void)? = nil) {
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
        iconView.image = .icon(.panelRight, size: 32) // cmux's own icons; the buttons show the icon of the tab each opens
        titleLabel.font = Typography.bodyEmphasized
        titleLabel.alignment = .center
        subtitleLabel.font = Typography.body
        subtitleLabel.alignment = .center
        subtitleLabel.preferredMaxLayoutWidth = 280
        hintLabel.font = Typography.caption
        hintLabel.alignment = .center
        hintLabel.isHidden = true
        chiefButton.isHidden = true // until ``opensChief``

        starts.orientation = .horizontal // side by side; stacked in a dock too narrow for both (`layout`)
        starts.spacing = Metrics.space5
        starts.alignment = .centerY
        starts.distribution = .fillEqually
        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel, starts, hintLabel])
        stack.orientation = .vertical
        stack.spacing = Metrics.space4
        stack.alignment = .centerX
        stack.setCustomSpacing(Metrics.space5, after: iconView)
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
            chiefButton.widthAnchor.constraint(equalTo: terminalButton.widthAnchor),
            chatButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 128),
        ])
        applyColors()
    }

    private static func button(_ title: String, icon: IconName, action: Selector, target: AnyObject) -> NSButton {
        let button = DockEmptyButton(title: title, target: target, action: action)
        button.image = .icon(icon, size: 15)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.isBordered = false // a flat pill on a quiet fill, no bezel (DockEmptyButton)
        button.keyEquivalent = "" // never the default button: no accent fill
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return button
    }

    /// The subtitle wraps to the dock's width (at most 280 pt), so a narrow dock keeps it whole.
    override public func layout() {
        let width = min(280, max(0, bounds.width - 2 * Metrics.space6))
        if subtitleLabel.preferredMaxLayoutWidth != width { subtitleLabel.preferredMaxLayoutWidth = width }
        let count = CGFloat(starts.arrangedSubviews.filter { !$0.isHidden }.count)
        let side: NSUserInterfaceLayoutOrientation = bounds.width < count * 128 + (count - 1) * Metrics.space5 + 2 * Metrics.space6 ? .vertical : .horizontal
        if starts.orientation != side { starts.orientation = side }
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

    /// A theme change does not reach a hidden view (a hidden dock), so the colors are read again when it shows.
    override public func viewDidUnhide() {
        super.viewDidUnhide()
        applyColors()
    }

    /// Colors resolve in this view's theme scope (its workspace's theme), and again when the theme or window changes.
    private func applyColors() {
        performWithTheme {
            let tone = Palette.textSecondary
            for label in [titleLabel, subtitleLabel, hintLabel] { label.textColor = tone }
            iconView.contentTintColor = tone
            for case let button as DockEmptyButton in [chatButton, terminalButton, chiefButton] {
                (button.fill, button.hover) = (Palette.groupFill, Palette.hoverFill)
                button.contentTintColor = tone
                button.attributedTitle = NSAttributedString(string: button.title, attributes: [.foregroundColor: tone, .font: Typography.body])
            }
        }
    }

    @objc private func newChat() { onNew?(.chat) }
    @objc private func newTerminal() { onNew?(.terminal) }
    @objc private func openChief() { onNew?(.chief) }

    /// Return opens New Chat also when no button has the keys (the page itself is first responder).
    override public func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76 { return newChat() }
        super.keyDown(with: event)
    }
}

/// One of the empty Dock page's choices: a flat rounded pill on the page's quiet fill, a shade lighter under the
/// pointer; no bezel and no accent.
@MainActor
final class DockEmptyButton: NSButton {
    var fill: NSColor = .clear { didSet { redraw() } }
    var hover: NSColor = .clear { didSet { redraw() } }
    private var hovered = false { didSet { redraw() } }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + 2 * Metrics.space6, height: size.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private func redraw() {
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (hovered ? hover : fill).cgColor
    }
}
