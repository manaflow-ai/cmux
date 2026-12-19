public import AppKit
import CmuxNextDesign

/// Single-stage main-area header bar (`52 pt` tall) showing the active project channel (or nested thread breadcrumb),
/// quiet role/presence metadata, Chief context toggle, and explicit remote workspace Share action.
@MainActor
final class CollabStageHeaderView: NSView {
    var onBackToChannel: (() -> Void)?
    var onToggleChief: (() -> Void)?
    var onShare: (() -> Void)?

    private let backButton = CollabChromeButton(title: CollabStrings.backToChannel, symbolName: "chevron.left")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let chiefButton = CollabChromeButton(title: "Chief", symbolName: "sparkles")
    private let shareButton = CollabChromeButton(title: CollabStrings.shareWorkspace, symbolName: "person.badge.plus")
    private var titleLeadingToView: NSLayoutConstraint?
    private var titleLeadingToBack: NSLayoutConstraint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.isHidden = true
        backButton.onPress = { [weak self] in self?.onBackToChannel?() }

        titleLabel.font = Typography.bodyEmphasized
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = Typography.caption
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        chiefButton.translatesAutoresizingMaskIntoConstraints = false
        chiefButton.onPress = { [weak self] in self?.onToggleChief?() }

        shareButton.translatesAutoresizingMaskIntoConstraints = false
        shareButton.onPress = { [weak self] in self?.onShare?() }

        [backButton, titleLabel, subtitleLabel, chiefButton, shareButton].forEach(addSubview)

        let toView = titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4)
        let toBack = titleLabel.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: Metrics.space2)
        titleLeadingToView = toView
        titleLeadingToBack = toBack
        toBack.isActive = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 52),

            backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            backButton.heightAnchor.constraint(equalToConstant: 26),

            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            toView,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chiefButton.leadingAnchor, constant: -Metrics.space2),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chiefButton.leadingAnchor, constant: -Metrics.space2),

            shareButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            shareButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            shareButton.heightAnchor.constraint(equalToConstant: 28),

            chiefButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            chiefButton.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor, constant: -Metrics.space2),
            chiefButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(state: CollabState) {
        let workspace = state.selectedWorkspace
        let channel = state.selectedChannel
        let thread = state.activeThread

        let inThread = thread != nil
        backButton.isHidden = !inThread
        titleLeadingToView?.isActive = !inThread
        titleLeadingToBack?.isActive = inThread

        if let workspace, let channel {
            titleLabel.stringValue = if let thread {
                "\(channel.displayName)  /  \(thread.title)"
            } else {
                channel.displayName
            }
            let onlineNames = state.activePresence.filter { $0.state == .online }.map(\.displayName)
            let presenceTail = onlineNames.isEmpty ? "" : " · \(onlineNames.prefix(3).joined(separator: ", ")) \(CollabStrings.onlineWord.lowercased())"
            subtitleLabel.stringValue = CollabStrings.workspaceSubtitle(role: workspace.role, epoch: workspace.memberEpoch) + presenceTail
            chiefButton.isHidden = workspace.isRevoked
            chiefButton.isSelected = state.chiefContextVisible
            shareButton.isHidden = !workspace.role.canManageShares || workspace.isRevoked
        } else if let workspace {
            titleLabel.stringValue = workspace.displayName
            subtitleLabel.stringValue = CollabStrings.workspaceSubtitle(role: workspace.role, epoch: workspace.memberEpoch)
            chiefButton.isHidden = true
            shareButton.isHidden = !workspace.role.canManageShares || workspace.isRevoked
        } else {
            titleLabel.stringValue = state.selectedTeam?.name ?? CollabStrings.pageTitle
            subtitleLabel.stringValue = CollabStrings.noTerminalAccessBadge
            chiefButton.isHidden = true
            shareButton.isHidden = state.privateRemoteWorkspaces.isEmpty
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            titleLabel.textColor = Palette.textPrimary
            subtitleLabel.textColor = Palette.textSecondary
            backButton.applyTheme()
            chiefButton.applyTheme()
            shareButton.applyTheme()
        }
    }
}
