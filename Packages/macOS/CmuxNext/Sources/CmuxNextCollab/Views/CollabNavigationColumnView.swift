public import AppKit
import CmuxNextDesign

/// Team navigation column (`244 pt` wide): active team header, shared remote workspaces, channels with
/// tabular unread badges, room presence, and clearly separated private local workspaces.
final class CollabNavigationColumnView: NSView {
    var onRefresh: (() -> Void)?
    var onSelectWorkspace: ((String) -> Void)?
    var onSelectChannel: ((String, String) -> Void)?
    var onCreateChannel: (() -> Void)?
    var onShareWorkspace: (() -> Void)?
    var onSelectPresence: ((CollabPresenceState) -> Void)?
    var onOpenPrivateLocalWorkspace: ((String) -> Void)?

    private let headerView = NSView()
    private let teamTitle = NSTextField(labelWithString: "")
    private let teamSubtitle = NSTextField(labelWithString: "")
    private let refreshButton = CollabChromeButton(symbolName: "arrow.clockwise", accessibilityLabel: CollabStrings.refreshTooltip)
    private let headerDivider = CollabHairlineView(vertical: false)

    private let scrollView = NSScrollView()
    private let stackView = NSStackView()

    private let footerDivider = CollabHairlineView(vertical: false)
    private let footerView = NSView()
    private let footerIcon = NSImageView()
    private let footerLabel = NSTextField(labelWithString: CollabStrings.localPrivacyFooter)

    private var rowViews: [CollabNavRowView] = []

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
        headerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerView)
        addSubview(headerDivider)

        teamTitle.font = Typography.bodyEmphasized
        teamTitle.lineBreakMode = .byTruncatingTail
        teamTitle.translatesAutoresizingMaskIntoConstraints = false

        teamSubtitle.font = Typography.captionDigits
        teamSubtitle.lineBreakMode = .byTruncatingTail
        teamSubtitle.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.translatesAutoresizingMaskIntoConstraints = false
        refreshButton.toolTip = CollabStrings.refreshTooltip
        refreshButton.onPress = { [weak self] in self?.onRefresh?() }

        headerView.addSubview(teamTitle)
        headerView.addSubview(teamSubtitle)
        headerView.addSubview(refreshButton)

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        let clipDoc = FlippedClipContentView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = Metrics.space1
        stackView.edgeInsets = NSEdgeInsets(top: Metrics.space2, left: Metrics.space2, bottom: Metrics.space3, right: Metrics.space2)
        stackView.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(stackView)
        scrollView.documentView = clipDoc

        footerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footerDivider)
        addSubview(footerView)

        let lockCfg = NSImage.SymbolConfiguration(pointSize: Metrics.smallIconSize - 1, weight: .regular)
        let lockImg = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: CollabStrings.privateBadge)?
            .withSymbolConfiguration(lockCfg)
        lockImg?.isTemplate = true
        footerIcon.image = lockImg
        footerIcon.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.font = Typography.caption
        footerLabel.lineBreakMode = .byWordWrapping
        footerLabel.maximumNumberOfLines = 2
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerView.addSubview(footerIcon)
        footerView.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 244),

            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 52),

            teamTitle.topAnchor.constraint(equalTo: headerView.topAnchor, constant: Metrics.space2),
            teamTitle.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: Metrics.space3),
            teamTitle.trailingAnchor.constraint(lessThanOrEqualTo: refreshButton.leadingAnchor, constant: -Metrics.space1),

            teamSubtitle.topAnchor.constraint(equalTo: teamTitle.bottomAnchor, constant: 2),
            teamSubtitle.leadingAnchor.constraint(equalTo: teamTitle.leadingAnchor),
            teamSubtitle.trailingAnchor.constraint(lessThanOrEqualTo: refreshButton.leadingAnchor, constant: -Metrics.space1),

            refreshButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            refreshButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -Metrics.space2),
            refreshButton.widthAnchor.constraint(equalToConstant: 32),
            refreshButton.heightAnchor.constraint(equalToConstant: 32),

            headerDivider.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            clipDoc.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            stackView.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerView.topAnchor),

            footerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            footerView.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),

            footerIcon.leadingAnchor.constraint(equalTo: footerView.leadingAnchor, constant: Metrics.space3),
            footerIcon.centerYAnchor.constraint(equalTo: footerView.centerYAnchor),
            footerIcon.widthAnchor.constraint(equalToConstant: 12),
            footerIcon.heightAnchor.constraint(equalToConstant: 12),

            footerLabel.leadingAnchor.constraint(equalTo: footerIcon.trailingAnchor, constant: Metrics.space2),
            footerLabel.trailingAnchor.constraint(equalTo: footerView.trailingAnchor, constant: -Metrics.space3),
            footerLabel.topAnchor.constraint(equalTo: footerView.topAnchor, constant: Metrics.space2),
            footerLabel.bottomAnchor.constraint(equalTo: footerView.bottomAnchor, constant: -Metrics.space2),
        ])
    }

    /// Rebuilds the navigation column sections from the latest `CollabState`.
    func update(state: CollabState) {
        teamTitle.stringValue = state.selectedTeam?.name ?? CollabStrings.pageTitle
        let onlineCount = state.activePresence.filter { $0.state == .online }.count
        let sharedCount = state.sharedWorkspaces.count
        teamSubtitle.stringValue = CollabStrings.teamSummary(sharedCount: sharedCount, onlineCount: onlineCount)

        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowViews.removeAll()

        // 1. Flat Channels list across the team's shared remote workspaces (Slack-style flat navigation).
        let flatChannels = state.flatTeamChannels
        let multipleWorkspaces = state.sharedWorkspaces.filter { !$0.isRevoked }.count > 1
        let canCreateChannel = state.selectedWorkspace.map { !$0.isRevoked && $0.role.canAppend } ?? false
        if !flatChannels.isEmpty || canCreateChannel {
            addSectionHeader(
                title: CollabStrings.sectionChannels,
                actionSymbol: canCreateChannel ? "plus" : nil,
                actionLabel: CollabStrings.newChannel
            ) { [weak self] in self?.onCreateChannel?() }

            for item in flatChannels {
                let isSelected = item.workspace.id == state.selectedWorkspaceID && item.channel.id == state.selectedChannelID
                let row = CollabNavRowView(
                    title: item.channel.displayName,
                    symbolName: nil,
                    badgeText: multipleWorkspaces ? item.workspace.displayName : nil,
                    unreadCount: item.channel.unreadCount,
                    statusDot: nil,
                    isSelected: isSelected,
                    isEmphasized: isSelected || item.channel.unreadCount > 0
                )
                row.onPress = { [weak self] in self?.onSelectChannel?(item.workspace.id, item.channel.id) }
                addFullWidth(row)
                rowViews.append(row)
            }
            addSpacer(Metrics.space2)
        }

        // 2. Shared Remote Workspaces
        let canShare = state.selectedWorkspace?.role.canManageShares == true || !state.privateRemoteWorkspaces.isEmpty
        addSectionHeader(title: CollabStrings.sectionSharedWorkspaces, actionSymbol: canShare ? "person.badge.plus" : nil, actionLabel: CollabStrings.shareWorkspace) { [weak self] in
            self?.onShareWorkspace?()
        }
        for workspace in state.sharedWorkspaces {
            let roleText = workspace.isRevoked ? CollabStrings.statusRevoked : CollabStrings.roleLabel(workspace.role)
            let row = CollabNavRowView(
                title: workspace.displayName,
                symbolName: workspace.isRevoked ? "exclamationmark.triangle" : "network",
                badgeText: roleText,
                unreadCount: 0,
                statusDot: workspace.isRevoked ? .danger : nil,
                isSelected: workspace.id == state.selectedWorkspaceID,
                isEmphasized: workspace.id == state.selectedWorkspaceID
            )
            row.onPress = { [weak self] in self?.onSelectWorkspace?(workspace.id) }
            addFullWidth(row)
            rowViews.append(row)
        }

        addSpacer(Metrics.space2)
        let toggleState: CollabPresenceState = state.selfPresence == .online ? .away : .online
        addSectionHeader(
            title: CollabStrings.sectionPresence,
            actionSymbol: state.selfPresence == .online ? "person.fill.checkmark" : "moon",
            actionLabel: CollabStrings.presenceLabel(toggleState)
        ) { [weak self] in self?.onSelectPresence?(toggleState) }

        for member in state.activePresence {
            let dot: CollabNavRowView.DotTone = switch member.state {
            case .online: .success
            case .away: .attention
            case .offline: .muted
            }
            let row = CollabNavRowView(
                title: member.displayName,
                symbolName: nil,
                badgeText: CollabStrings.presenceLabel(member.state),
                unreadCount: 0,
                statusDot: dot,
                isSelected: false,
                isEmphasized: member.state == .online
            )
            addFullWidth(row)
            rowViews.append(row)
        }

        if !state.privateLocalWorkspaces.isEmpty {
            addSpacer(Metrics.space2)
            addSectionHeader(title: CollabStrings.sectionPrivateLocal, actionSymbol: nil, actionLabel: nil, onAction: nil)
            for local in state.privateLocalWorkspaces.prefix(6) {
                let row = CollabNavRowView(
                    title: local.title,
                    symbolName: "lock",
                    badgeText: CollabStrings.privateBadge,
                    unreadCount: 0,
                    statusDot: nil,
                    isSelected: false,
                    isEmphasized: false
                )
                row.onPress = { [weak self] in self?.onOpenPrivateLocalWorkspace?(local.id) }
                addFullWidth(row)
                rowViews.append(row)
            }
        }

        applyTheme()
    }

    private func addSectionHeader(title: String, actionSymbol: String?, actionLabel: String?, onAction: (() -> Void)?) {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: title)
        label.font = Typography.header
        label.translatesAutoresizingMaskIntoConstraints = false
        label.identifier = NSUserInterfaceItemIdentifier("collab.section.header")
        header.addSubview(label)

        var constraints: [NSLayoutConstraint] = [
            header.heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: Metrics.space2),
            label.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ]
        if let actionSymbol, let onAction {
            let button = CollabChromeButton(symbolName: actionSymbol, accessibilityLabel: actionLabel)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.toolTip = actionLabel
            button.onPress = onAction
            header.addSubview(button)
            constraints += [
                button.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -Metrics.space1),
                button.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 24),
                button.heightAnchor.constraint(equalToConstant: 24),
                label.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -Metrics.space1),
            ]
        } else {
            constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -Metrics.space2))
        }
        NSLayoutConstraint.activate(constraints)
        addFullWidth(header)
    }

    private func addSpacer(_ height: CGFloat) {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.heightAnchor.constraint(equalToConstant: height).isActive = true
        addFullWidth(spacer)
    }

    private func addFullWidth(_ view: NSView) {
        stackView.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: -(Metrics.space2 * 2)).isActive = true
    }

    func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = Palette.sidebarBackground.cgColor
            teamTitle.textColor = Palette.textPrimary
            teamSubtitle.textColor = Palette.textSecondary
            footerIcon.contentTintColor = Palette.textTertiary
            footerLabel.textColor = Palette.textTertiary
            headerDivider.applyTheme()
            footerDivider.applyTheme()
            refreshButton.applyTheme()
            for row in rowViews { row.applyTheme() }
            for view in stackView.arrangedSubviews {
                for child in view.subviews {
                    if let label = child as? NSTextField, label.identifier?.rawValue == "collab.section.header" {
                        label.textColor = Palette.textSecondary
                    } else if let button = child as? CollabChromeButton {
                        button.applyTheme()
                    }
                }
            }
        }
    }
}

private final class FlippedClipContentView: NSView {
    override var isFlipped: Bool { true }
}
