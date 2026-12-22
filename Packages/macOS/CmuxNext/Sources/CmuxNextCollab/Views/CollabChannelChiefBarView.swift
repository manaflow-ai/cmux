public import AppKit
import CmuxNextDesign

/// Quiet inline Channel Chief Context + Linked Workspaces bar displayed inside `CollabChannelStageView`.
///
/// Gives each project channel its own isolated Chief context summary and one-click jumps into each linked remote
/// workspace's existing cmux panes — zero gradients, zero noisy cards, native cmux hairlines and typography.
@MainActor
final class CollabChannelChiefBarView: NSView {
    var onOpenLinkedWorkspace: ((String) -> Void)?
    var onAskChief: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let askChiefButton = CollabChromeButton(title: CollabStrings.askChief, symbolName: "sparkles")
    private let workspaceRow = NSStackView()
    private let workspaceCaption = NSTextField(labelWithString: CollabStrings.linkedWorkspacesLabel)
    private let bottomHairline = NSView()
    private var workspaceButtons: [CollabChromeButton] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func buildLayout() {
        iconView.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: Metrics.smallIconSize, weight: TypeScale.emphasis)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.font = Typography.bodyEmphasized
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        statusLabel.font = Typography.caption
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        askChiefButton.translatesAutoresizingMaskIntoConstraints = false
        askChiefButton.onPress = { [weak self] in self?.onAskChief?() }
        addSubview(askChiefButton)

        summaryLabel.font = Typography.caption
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(summaryLabel)

        workspaceCaption.font = Typography.caption
        workspaceCaption.translatesAutoresizingMaskIntoConstraints = false
        workspaceRow.orientation = .horizontal
        workspaceRow.alignment = .centerY
        workspaceRow.spacing = Metrics.space2
        workspaceRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(workspaceRow)

        bottomHairline.wantsLayer = true
        bottomHairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomHairline)

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2 + 2),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Metrics.space1 + 2),

            statusLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: Metrics.space2),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: askChiefButton.leadingAnchor, constant: -Metrics.space2),

            askChiefButton.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            askChiefButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space4),
            askChiefButton.heightAnchor.constraint(equalToConstant: 24),

            summaryLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            summaryLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space4),

            workspaceRow.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: Metrics.space2),
            workspaceRow.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            workspaceRow.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space4),
            workspaceRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space2),

            bottomHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: Metrics.lineWidth(1)),
        ])
    }

    func update(context: CollabChannelChiefContext?, linkedWorkspaces: [CollabSharedWorkspace], canCompose: Bool) {
        guard let context else {
            isHidden = true
            return
        }
        isHidden = false
        titleLabel.stringValue = context.displayName
        statusLabel.stringValue = switch context.status {
        case .idle: "· \(CollabStrings.chiefStatusReady)"
        case .working: "· \(CollabStrings.chiefStatusWorking)"
        case .waiting: "· \(CollabStrings.chiefStatusWaiting)"
        }
        summaryLabel.stringValue = context.scopeSummary
        askChiefButton.isEnabled = canCompose

        // visible-only: bounded linked workspace chips capped at maxVisibleWorkspaceLinks (12)
        for view in workspaceRow.arrangedSubviews {
            workspaceRow.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        workspaceButtons.removeAll()
        let maxVisibleWorkspaceLinks = 12
        if !linkedWorkspaces.isEmpty {
            workspaceRow.isHidden = false
            workspaceRow.addArrangedSubview(workspaceCaption)
            for ws in linkedWorkspaces.prefix(maxVisibleWorkspaceLinks) {
                let button = CollabChromeButton(
                    title: ws.displayName,
                    symbolName: "cloud",
                    accessibilityLabel: "\(CollabStrings.openInCmux): \(ws.displayName)"
                )
                button.isEnabled = !ws.isRevoked
                button.heightAnchor.constraint(equalToConstant: 24).isActive = true
                button.onPress = { [weak self] in self?.onOpenLinkedWorkspace?(ws.id) }
                workspaceRow.addArrangedSubview(button)
                workspaceButtons.append(button)
            }
        } else {
            workspaceRow.isHidden = true
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = Palette.chromeBackground.cgColor
            iconView.contentTintColor = Palette.textSecondary
            titleLabel.textColor = Palette.textPrimary
            statusLabel.textColor = Palette.textTertiary
            summaryLabel.textColor = Palette.textSecondary
            workspaceCaption.textColor = Palette.textTertiary
            bottomHairline.layer?.backgroundColor = Palette.separator.cgColor
            askChiefButton.applyTheme()
            for button in workspaceButtons { button.applyTheme() }
        }
    }
}
