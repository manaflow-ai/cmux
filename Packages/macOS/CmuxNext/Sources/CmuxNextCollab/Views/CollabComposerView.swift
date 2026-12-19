public import AppKit
import CmuxNextDesign

/// Native AppKit channel message composer with `Enter` send, explicit collaboration focus update trigger,
/// and clean viewer/revoked read-only states.
final class CollabComposerView: NSView, NSTextFieldDelegate {
    var onSendText: ((String) -> Void)?
    var onSendCollaborationFocus: (() -> Void)?

    private let container = NSView()
    private let inputField = NSTextField()
    private let focusButton = CollabChromeButton(title: CollabStrings.shareSelection, symbolName: "cursorarrow.click.2")
    private let sendButton = CollabChromeButton(title: CollabStrings.send, symbolName: "arrow.up")
    private var canCompose = true

    /// Primary responder view used by `InternalPageView` focus handoff.
    var focusTarget: NSView { inputField }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func buildLayout() {
        container.wantsLayer = true
        container.layer?.cornerRadius = Metrics.buttonContainer(padding: Metrics.space2).outerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.borderWidth = Metrics.lineWidth(1)
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(container)

        inputField.isBordered = false
        inputField.drawsBackground = false
        inputField.focusRingType = .none
        inputField.font = Typography.body
        inputField.placeholderString = CollabStrings.composerPlaceholder
        inputField.delegate = self
        inputField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        inputField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        inputField.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(inputField)

        focusButton.translatesAutoresizingMaskIntoConstraints = false
        focusButton.onPress = { [weak self] in self?.onSendCollaborationFocus?() }
        container.addSubview(focusButton)

        sendButton.isProminent = true
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.onPress = { [weak self] in self?.submitCurrentText() }
        container.addSubview(sendButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 64),

            container.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space4),
            container.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space3),

            inputField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Metrics.space3),
            inputField.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            inputField.trailingAnchor.constraint(equalTo: focusButton.leadingAnchor, constant: -Metrics.space2),

            focusButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            focusButton.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -Metrics.space1),
            focusButton.heightAnchor.constraint(equalToConstant: 28),

            sendButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            sendButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Metrics.space2),
            sendButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    /// Updates composer availability based on active channel, active thread, role, and revocation.
    func update(channel: CollabChannel?, thread: CollabThreadSummary? = nil, role: CollabWorkspaceRole?, isRevoked: Bool) {
        if isRevoked {
            canCompose = false
            inputField.placeholderString = CollabStrings.composerRevoked
        } else if let role, !role.canAppend {
            canCompose = false
            inputField.placeholderString = CollabStrings.composerViewerOnly
        } else if let channel {
            canCompose = true
            inputField.placeholderString = CollabStrings.composerPlaceholder(for: channel, thread: thread)
        } else {
            canCompose = false
            inputField.placeholderString = CollabStrings.composerPlaceholder
        }
        inputField.isEditable = canCompose
        inputField.isEnabled = canCompose
        focusButton.isEnabled = canCompose
        updateSendEnabled()
        applyTheme()
    }

    /// Prefills an `@chief ` mention in the channel composer and focuses the input cleanly.
    func prefillChiefPrompt() {
        guard canCompose else { return }
        if !inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("@chief") {
            inputField.stringValue = "@chief " + inputField.stringValue
        }
        updateSendEnabled()
        FocusRoute(.person, "focus collab composer for @chief mention").moveKeyboard(in: window, to: inputField)
    }

    func controlTextDidChange(_ obj: Notification) {
        updateSendEnabled()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitCurrentText()
            return true
        }
        return false
    }

    private func updateSendEnabled() {
        let hasText = !inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.isEnabled = canCompose && hasText
    }

    private func submitCurrentText() {
        guard canCompose else { return }
        let text = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        inputField.stringValue = ""
        updateSendEnabled()
        onSendText?(text)
    }

    func applyTheme() {
        performWithTheme {
            container.layer?.backgroundColor = Palette.chromeBackground.cgColor
            container.layer?.borderColor = Palette.separator.cgColor
            container.layer?.borderWidth = Metrics.lineWidth(1)
            inputField.textColor = canCompose ? Palette.textPrimary : Palette.textTertiary
            focusButton.applyTheme()
            sendButton.applyTheme()
        }
    }
}

/// Designed empty / revoked / onboarding state card (`emil-ui-polish` #11).
final class CollabEmptyStateView: NSView {
    var onPrimaryAction: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = CollabChromeButton()
    private var isDanger = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Metrics.space2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = Typography.title
        titleLabel.alignment = .center
        bodyLabel.font = Typography.body
        bodyLabel.alignment = .center
        bodyLabel.maximumNumberOfLines = 3
        bodyLabel.preferredMaxLayoutWidth = 380

        actionButton.isProminent = true
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.onPress = { [weak self] in self?.onPrimaryAction?() }

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(bodyLabel)
        stack.addArrangedSubview(actionButton)
        stack.setCustomSpacing(Metrics.space3, after: bodyLabel)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
            actionButton.heightAnchor.constraint(equalToConstant: 32),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(symbolName: String, title: String, body: String, buttonTitle: String?, isDanger: Bool = false) {
        self.isDanger = isDanger
        let cfg = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        iconView.image = img
        titleLabel.stringValue = title
        bodyLabel.stringValue = body
        if let buttonTitle {
            actionButton.title = buttonTitle
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            iconView.contentTintColor = isDanger ? Palette.danger : Palette.textSecondary
            titleLabel.textColor = Palette.textPrimary
            bodyLabel.textColor = Palette.textSecondary
            actionButton.applyTheme()
        }
    }
}
