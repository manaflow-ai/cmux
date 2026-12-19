public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// Root native AppKit view for the isolated Teams & Multiplayer Collaboration experience.
///
/// Renders three cleanly divided columns using cmux's Ghostty-derived `Palette` tokens and `Typography`:
/// 1. Leading Team Switcher Rail (`CollabTeamRailView`) — switches between Personal workspaces and Teams.
/// 2. Team Navigation Column (`CollabNavigationColumnView`) — shared remote workspaces, channels, presence, private locals.
/// 3. Active Channel & Collaboration Stage — header, live collaboration focus strip, virtualized timeline, and composer.
@MainActor
public final class CollabSurfaceView: NSView {
    /// Observable collaboration store driving this view.
    public let store: CollabStore

    /// Primary responder view used by `InternalPageView` focus handoff.
    public var primaryInputView: NSView { composerView.focusTarget }

    private let teamRail = CollabTeamRailView()
    private let railDivider = CollabHairlineView(vertical: true)
    private let navColumn = CollabNavigationColumnView()
    private let navDivider = CollabHairlineView(vertical: true)

    private let stageView = NSView()
    private let stageHeader = CollabStageHeaderView()
    private let stageHeaderDivider = CollabHairlineView(vertical: false)

    private let bannerView = NSView()
    private let bannerLabel = NSTextField(labelWithString: "")
    private let bannerDismissButton = CollabChromeButton(title: CollabStrings.dismiss)
    private var bannerHeight: NSLayoutConstraint?

    private let collabStripView = NSView()
    private let collabStripLabel = NSTextField(labelWithString: "")
    private var collabStripHeight: NSLayoutConstraint?

    private let timelineView = CollabTimelineView()
    private let emptyStateView = CollabEmptyStateView()
    private let composerDivider = CollabHairlineView(vertical: false)
    private let composerView = CollabComposerView()

    private let shareSheet = CollabShareSheetView()
    private let newChannelSheet = CollabNewChannelSheetView()

    private var stateObservation: OwnedTask?
    private var focusCounter = 0

    /// Creates a native Teams & Collaboration surface bound to `store`.
    public init(store: CollabStore) {
        self.store = store
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 680))
        wantsLayer = true
        buildLayout()
        wireCallbacks()
        render(store.state)
        observeStore()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// Re-renders synchronously (useful for deterministic screenshot captures).
    public func renderNow() {
        render(store.state)
        applyTheme()
        layoutSubtreeIfNeeded()
    }

    /// Presents or hides the explicit share remote workspace modal programmatically.
    public func setShareSheetVisible(_ visible: Bool) {
        if visible { shareSheet.configure(state: store.state) }
        shareSheet.isHidden = !visible
    }

    private func buildLayout() {
        for sub in [teamRail, railDivider, navColumn, navDivider, stageView] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
        }
        stageView.wantsLayer = true

        bannerView.wantsLayer = true
        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerLabel.font = Typography.caption
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerLabel.translatesAutoresizingMaskIntoConstraints = false
        bannerDismissButton.translatesAutoresizingMaskIntoConstraints = false
        bannerView.addSubview(bannerLabel)
        bannerView.addSubview(bannerDismissButton)

        collabStripView.wantsLayer = true
        collabStripView.translatesAutoresizingMaskIntoConstraints = false
        collabStripLabel.font = Typography.captionDigits
        collabStripLabel.lineBreakMode = .byTruncatingTail
        collabStripLabel.translatesAutoresizingMaskIntoConstraints = false
        collabStripView.addSubview(collabStripLabel)

        for sub in [
            stageHeader, stageHeaderDivider, bannerView, collabStripView,
            timelineView, emptyStateView, composerDivider, composerView,
        ] as [NSView] {
            stageView.addSubview(sub)
        }

        shareSheet.isHidden = true
        newChannelSheet.isHidden = true
        addSubview(shareSheet)
        addSubview(newChannelSheet)

        let bHeight = bannerView.heightAnchor.constraint(equalToConstant: 0)
        bannerHeight = bHeight
        bannerView.isHidden = true

        let cHeight = collabStripView.heightAnchor.constraint(equalToConstant: 0)
        collabStripHeight = cHeight
        collabStripView.isHidden = true

        NSLayoutConstraint.activate([
            teamRail.topAnchor.constraint(equalTo: topAnchor),
            teamRail.leadingAnchor.constraint(equalTo: leadingAnchor),
            teamRail.bottomAnchor.constraint(equalTo: bottomAnchor),

            railDivider.topAnchor.constraint(equalTo: topAnchor),
            railDivider.leadingAnchor.constraint(equalTo: teamRail.trailingAnchor),
            railDivider.bottomAnchor.constraint(equalTo: bottomAnchor),

            navColumn.topAnchor.constraint(equalTo: topAnchor),
            navColumn.leadingAnchor.constraint(equalTo: railDivider.trailingAnchor),
            navColumn.bottomAnchor.constraint(equalTo: bottomAnchor),

            navDivider.topAnchor.constraint(equalTo: topAnchor),
            navDivider.leadingAnchor.constraint(equalTo: navColumn.trailingAnchor),
            navDivider.bottomAnchor.constraint(equalTo: bottomAnchor),

            stageView.topAnchor.constraint(equalTo: topAnchor),
            stageView.leadingAnchor.constraint(equalTo: navDivider.trailingAnchor),
            stageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stageView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stageHeader.topAnchor.constraint(equalTo: stageView.topAnchor),
            stageHeader.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            stageHeader.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),

            stageHeaderDivider.topAnchor.constraint(equalTo: stageHeader.bottomAnchor),
            stageHeaderDivider.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            stageHeaderDivider.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),

            bannerView.topAnchor.constraint(equalTo: stageHeaderDivider.bottomAnchor),
            bannerView.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            bannerView.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            bHeight,

            bannerLabel.leadingAnchor.constraint(equalTo: bannerView.leadingAnchor, constant: Metrics.space4),
            bannerLabel.centerYAnchor.constraint(equalTo: bannerView.centerYAnchor),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: bannerDismissButton.leadingAnchor, constant: -Metrics.space2),

            bannerDismissButton.trailingAnchor.constraint(equalTo: bannerView.trailingAnchor, constant: -Metrics.space3),
            bannerDismissButton.centerYAnchor.constraint(equalTo: bannerView.centerYAnchor),
            bannerDismissButton.heightAnchor.constraint(equalToConstant: 22),

            collabStripView.topAnchor.constraint(equalTo: bannerView.bottomAnchor),
            collabStripView.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            collabStripView.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            cHeight,

            collabStripLabel.leadingAnchor.constraint(equalTo: collabStripView.leadingAnchor, constant: Metrics.space4),
            collabStripLabel.trailingAnchor.constraint(equalTo: collabStripView.trailingAnchor, constant: -Metrics.space4),
            collabStripLabel.centerYAnchor.constraint(equalTo: collabStripView.centerYAnchor),

            timelineView.topAnchor.constraint(equalTo: collabStripView.bottomAnchor),
            timelineView.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            timelineView.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            timelineView.bottomAnchor.constraint(equalTo: composerDivider.topAnchor),

            emptyStateView.topAnchor.constraint(equalTo: collabStripView.bottomAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: composerDivider.topAnchor),

            composerDivider.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            composerDivider.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            composerDivider.bottomAnchor.constraint(equalTo: composerView.topAnchor),

            composerView.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            composerView.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            composerView.bottomAnchor.constraint(equalTo: stageView.bottomAnchor),

            shareSheet.topAnchor.constraint(equalTo: topAnchor),
            shareSheet.leadingAnchor.constraint(equalTo: leadingAnchor),
            shareSheet.trailingAnchor.constraint(equalTo: trailingAnchor),
            shareSheet.bottomAnchor.constraint(equalTo: bottomAnchor),

            newChannelSheet.topAnchor.constraint(equalTo: topAnchor),
            newChannelSheet.leadingAnchor.constraint(equalTo: leadingAnchor),
            newChannelSheet.trailingAnchor.constraint(equalTo: trailingAnchor),
            newChannelSheet.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func wireCallbacks() {
        teamRail.onSelectPersonal = { [weak self] in self?.store.openPersonalWorkspace(id: nil) }
        teamRail.onSelectTeam = { [weak self] id in Task { [weak self] in await self?.store.selectTeam(id: id) } }
        navColumn.onRefresh = { [weak self] in Task { [weak self] in await self?.store.refresh() } }
        navColumn.onSelectWorkspace = { [weak self] id in Task { [weak self] in await self?.store.selectWorkspace(id: id) } }
        navColumn.onSelectChannel = { [weak self] ws, ch in Task { [weak self] in await self?.store.openChannel(workspaceID: ws, channelID: ch) } }
        navColumn.onCreateChannel = { [weak self] in
            self?.newChannelSheet.isHidden = false
            self?.newChannelSheet.reset()
        }
        navColumn.onShareWorkspace = { [weak self] in self?.setShareSheetVisible(true) }
        navColumn.onSelectPresence = { [weak self] presence in Task { [weak self] in await self?.store.updatePresence(presence) } }
        navColumn.onOpenPrivateLocalWorkspace = { [weak self] localID in self?.store.openPersonalWorkspace(id: localID) }
        stageHeader.onOpenRemote = { [weak self] in
            guard let self, let ws = store.state.selectedWorkspace else { return }
            _ = store.revealSharedWorkspaceInCmux(ws)
        }
        stageHeader.onShare = { [weak self] in self?.setShareSheetVisible(true) }
        bannerDismissButton.onPress = { [weak self] in self?.store.clearError() }
        timelineView.onLoadMore = { [weak self] in
            guard let self, let key = store.state.activeChannelKey else { return }
            Task { [weak self] in await self?.store.backfillChannel(workspaceID: key.workspaceID, channelID: key.channelID) }
        }
        composerView.onSendText = { [weak self] text in Task { [weak self] in _ = try? await self?.store.sendMessage(text) } }
        composerView.onSendCollaborationFocus = { [weak self] in
            guard let self else { return }
            focusCounter += 1
            let start = focusCounter * 4
            let update = CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: start, end: start + 5))
            Task { [weak self] in _ = try? await self?.store.sendCollaborationUpdate(update) }
        }
        shareSheet.onDismiss = { [weak self] in self?.setShareSheetVisible(false) }
        shareSheet.onGrantShare = { [weak self] wsID, userID, role in
            Task { [weak self] in
                _ = try? await self?.store.shareRemoteWorkspace(workspaceID: wsID, userID: userID, role: role)
                if let self { shareSheet.configure(state: store.state) }
            }
        }
        shareSheet.onRevokeShare = { [weak self] wsID, userID in
            Task { [weak self] in
                try? await self?.store.revokeWorkspaceShare(workspaceID: wsID, userID: userID)
                if let self { shareSheet.configure(state: store.state) }
            }
        }
        newChannelSheet.onDismiss = { [weak self] in self?.newChannelSheet.isHidden = true }
        newChannelSheet.onCreate = { [weak self] name in
            self?.newChannelSheet.isHidden = true
            Task { [weak self] in _ = try? await self?.store.createChannel(name: name) }
        }
    }

    private func observeStore() {
        let store = store
        stateObservation = Task { [weak self] in
            for await snapshot in ObservationStream({ store.state }) {
                self?.render(snapshot)
            }
        }.owned()
    }

    private func render(_ state: CollabState) {
        teamRail.update(teams: state.teams, selectedTeamID: state.selectedTeamID, connectionState: state.connectionState)
        navColumn.update(state: state)
        stageHeader.update(state: state)

        let bannerText: String? = if state.revokedBanner != nil {
            CollabStrings.composerRevoked
        } else if case let .reconnecting(attempt, _) = state.connectionState {
            "\(CollabStrings.statusReconnecting) (#\(attempt))"
        } else {
            state.lastError
        }
        if let bannerText {
            bannerLabel.stringValue = bannerText
            bannerView.isHidden = false
            bannerHeight?.constant = 30
            bannerDismissButton.isHidden = state.revokedBanner != nil
        } else {
            bannerView.isHidden = true
            bannerHeight?.constant = 0
        }

        let workspace = state.selectedWorkspace
        let collaborations = state.activeCollaborations
        if !collaborations.isEmpty && workspace?.isRevoked != true {
            let summary = collaborations.sorted { $0.key < $1.key }.map { actor, body in
                let range = body.selection.map { " \($0.start)–\($0.end)" } ?? ""
                return "\(actor): \(body.resourceID) \(body.operation)\(range)"
            }.joined(separator: "   ·   ")
            collabStripLabel.stringValue = summary
            collabStripView.isHidden = false
            collabStripHeight?.constant = 28
        } else {
            collabStripView.isHidden = true
            collabStripHeight?.constant = 0
        }

        let events = state.activeEvents
        let hasMore = state.activeChannelKey.flatMap { state.hasMoreByChannel[$0] } ?? false
        if workspace?.isRevoked == true {
            timelineView.isHidden = true
            emptyStateView.isHidden = false
            emptyStateView.configure(
                symbolName: "hand.raised.slash",
                title: CollabStrings.emptyTitleRevoked,
                body: CollabStrings.emptyBodyRevoked,
                buttonTitle: CollabStrings.backToPersonal,
                isDanger: true
            )
            emptyStateView.onPrimaryAction = { [weak self] in self?.store.openPersonalWorkspace(id: nil) }
        } else if workspace == nil {
            timelineView.isHidden = true
            emptyStateView.isHidden = false
            emptyStateView.configure(
                symbolName: "person.2.wave.2",
                title: CollabStrings.emptyTitleNoWorkspaces,
                body: CollabStrings.emptyBodyNoWorkspaces,
                buttonTitle: state.privateRemoteWorkspaces.isEmpty ? CollabStrings.backToPersonal : CollabStrings.shareWorkspace
            )
            emptyStateView.onPrimaryAction = { [weak self] in
                guard let self else { return }
                if store.state.privateRemoteWorkspaces.isEmpty { store.openPersonalWorkspace(id: nil) } else { setShareSheetVisible(true) }
            }
        } else if events.isEmpty {
            timelineView.isHidden = true
            emptyStateView.isHidden = false
            emptyStateView.configure(
                symbolName: "bubble.left.and.bubble.right",
                title: CollabStrings.emptyTitleNoMessages,
                body: CollabStrings.emptyBodyNoMessages,
                buttonTitle: nil
            )
        } else {
            emptyStateView.isHidden = true
            timelineView.isHidden = false
            timelineView.update(events: events, hasMore: hasMore)
        }

        composerView.update(channel: state.selectedChannel, role: workspace?.role, isRevoked: workspace?.isRevoked == true)
        if !shareSheet.isHidden { shareSheet.configure(state: state) }
        applyTheme()
    }

    private func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = Palette.paneFill.cgColor
            stageView.layer?.backgroundColor = Palette.contentBackground.cgColor
            bannerView.layer?.backgroundColor = (store.state.revokedBanner != nil ? Palette.danger : Palette.chromeBackground).withAlphaComponent(0.14).cgColor
            bannerLabel.textColor = store.state.revokedBanner != nil ? Palette.danger : Palette.textPrimary
            collabStripView.layer?.backgroundColor = Palette.chromeBackground.cgColor
            collabStripLabel.textColor = Palette.textSecondary
            teamRail.applyTheme()
            railDivider.applyTheme()
            navColumn.applyTheme()
            navDivider.applyTheme()
            stageHeader.applyTheme()
            stageHeaderDivider.applyTheme()
            composerDivider.applyTheme()
            bannerDismissButton.applyTheme()
            timelineView.applyTheme()
            emptyStateView.applyTheme()
            composerView.applyTheme()
            shareSheet.applyTheme()
            newChannelSheet.applyTheme()
        }
    }
}
