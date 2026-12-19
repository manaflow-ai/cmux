public import AppKit
import CmuxNextDesign

/// Stage header bar (`52 pt` tall) showing active channel/workspace title, privacy metadata line,
/// and action buttons (`Open Remote`, `Share…`).
final class CollabStageHeaderView: NSView {
    var onOpenRemote: (() -> Void)?
    var onShare: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let openRemoteButton = CollabChromeButton(title: CollabStrings.openInCmux, symbolName: "arrow.up.right.square")
    private let shareButton = CollabChromeButton(title: CollabStrings.shareWorkspace, symbolName: "person.badge.plus")

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = Typography.bodyEmphasized
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = Typography.caption
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        openRemoteButton.translatesAutoresizingMaskIntoConstraints = false
        openRemoteButton.onPress = { [weak self] in self?.onOpenRemote?() }

        shareButton.translatesAutoresizingMaskIntoConstraints = false
        shareButton.onPress = { [weak self] in self?.onShare?() }

        addSubview(titleLabel)
        addSubview(subtitleLabel)
        addSubview(openRemoteButton)
        addSubview(shareButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 52),

            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openRemoteButton.leadingAnchor, constant: -Metrics.space2),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: openRemoteButton.leadingAnchor, constant: -Metrics.space2),

            shareButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            shareButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            shareButton.heightAnchor.constraint(equalToConstant: 28),

            openRemoteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            openRemoteButton.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor, constant: -Metrics.space2),
            openRemoteButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(state: CollabState) {
        let workspace = state.selectedWorkspace
        let channel = state.selectedChannel
        if let workspace {
            let channelName = channel?.displayName ?? workspace.displayName
            titleLabel.stringValue = channel != nil ? "\(channelName)  ·  \(workspace.displayName)" : workspace.displayName
            subtitleLabel.stringValue = CollabStrings.workspaceSubtitle(role: workspace.role, epoch: workspace.memberEpoch)
            openRemoteButton.isHidden = workspace.isRevoked
            shareButton.isHidden = !workspace.role.canManageShares || workspace.isRevoked
        } else {
            titleLabel.stringValue = state.selectedTeam?.name ?? CollabStrings.pageTitle
            subtitleLabel.stringValue = CollabStrings.noTerminalAccessBadge
            openRemoteButton.isHidden = true
            shareButton.isHidden = state.privateRemoteWorkspaces.isEmpty
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            titleLabel.textColor = Palette.textPrimary
            subtitleLabel.textColor = Palette.textSecondary
            openRemoteButton.applyTheme()
            shareButton.applyTheme()
        }
    }
}
