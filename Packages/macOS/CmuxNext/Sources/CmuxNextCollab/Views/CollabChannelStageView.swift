public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// Single-stage main-area view for a selected Project Channel or Thread with its own isolated Chief context.
///
/// Supersedes the standalone 3-column Teams page: navigation lives inside cmux's native primary sidebar tree
/// (zero second rail, zero duplicate navigation column). Clicking a linked workspace jumps straight to that
/// workspace's existing cmux panes.
@MainActor
public final class CollabChannelStageView: NSView {
    private let store: CollabStore
    private let stageHeader = CollabStageHeaderView()
    private let bannerView = CollabBannerView()
    private let chiefBar = CollabChannelChiefBarView()
    private let timelineView = CollabTimelineView()
    private let emptyStateView = CollabEmptyStateView()
    private let composerView = CollabComposerView()
    private let headerDivider = NSView()
    private let shareSheet = CollabShareSheetView()
    private var observationTask: OwnedTask?
    private var bannerHeightConstraint: NSLayoutConstraint?
    private var chiefBarCollapsedHeight: NSLayoutConstraint?

    /// Primary input view for `InternalPageView` keyboard focus handoff.
    public var focusTarget: NSView { composerView.focusTarget }

    public init(store: CollabStore) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.collab.channelStage")
        buildLayout()
        wireCallbacks()
        render(store.state)
        startObserving()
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

    /// Synchronously applies the current `store.state` (used by deterministic captures).
    public func renderNow() {
        render(store.state)
        layoutSubtreeIfNeeded()
    }

    /// Presents or dismisses the explicit remote workspace share overlay.
    public func setShareSheetVisible(_ visible: Bool) {
        if visible {
            shareSheet.configure(state: store.state)
            shareSheet.isHidden = false
            shareSheet.applyTheme()
        } else {
            shareSheet.isHidden = true
        }
    }

    private func buildLayout() {
        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        shareSheet.isHidden = true

        [stageHeader, headerDivider, bannerView, chiefBar, timelineView, emptyStateView, composerView, shareSheet].forEach(addSubview)

        let bannerHeight = bannerView.heightAnchor.constraint(equalToConstant: 0)
        bannerHeightConstraint = bannerHeight
        bannerView.isHidden = true

        let chiefCollapsed = chiefBar.heightAnchor.constraint(equalToConstant: 0)
        chiefBarCollapsedHeight = chiefCollapsed
        chiefCollapsed.isActive = false

        NSLayoutConstraint.activate([
            stageHeader.topAnchor.constraint(equalTo: topAnchor),
            stageHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            stageHeader.trailingAnchor.constraint(equalTo: trailingAnchor),

            headerDivider.topAnchor.constraint(equalTo: stageHeader.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: Metrics.lineWidth(1)),

            bannerView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            bannerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bannerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bannerHeight,

            chiefBar.topAnchor.constraint(equalTo: bannerView.bottomAnchor),
            chiefBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            chiefBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            timelineView.topAnchor.constraint(equalTo: chiefBar.bottomAnchor),
            timelineView.leadingAnchor.constraint(equalTo: leadingAnchor),
            timelineView.trailingAnchor.constraint(equalTo: trailingAnchor),
            timelineView.bottomAnchor.constraint(equalTo: composerView.topAnchor),

            emptyStateView.topAnchor.constraint(equalTo: chiefBar.bottomAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: composerView.topAnchor),

            composerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            composerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            shareSheet.topAnchor.constraint(equalTo: topAnchor),
            shareSheet.leadingAnchor.constraint(equalTo: leadingAnchor),
            shareSheet.trailingAnchor.constraint(equalTo: trailingAnchor),
            shareSheet.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyTheme()
    }

    private func wireCallbacks() {
        stageHeader.onBackToChannel = { [weak self] in
            self?.store.exitThread()
        }
        stageHeader.onToggleChief = { [weak self] in
            self?.store.toggleChiefContextVisible()
        }
        stageHeader.onShare = { [weak self] in
            self?.setShareSheetVisible(true)
        }
        chiefBar.onOpenLinkedWorkspace = { [weak self] workspaceID in
            _ = self?.store.openLinkedWorkspace(id: workspaceID)
        }
        chiefBar.onAskChief = { [weak self] in
            self?.composerView.prefillChiefPrompt()
        }
        bannerView.onDismiss = { [weak self] in
            self?.store.clearError()
        }
        timelineView.onLoadMore = { [weak self] in
            guard let self, let key = self.store.state.activeChannelKey else { return }
            Task { [weak self] in
                await self?.store.backfillChannel(workspaceID: key.workspaceID, channelID: key.channelID, after: 0, limit: 200)
            }
        }
        composerView.onSendText = { [weak self] text in
            Task { [weak self] in _ = try? await self?.store.sendThreadMessage(text) }
        }
        composerView.onSendCollaborationFocus = { [weak self] in
            let body = CollabCollaborationBody(resourceID: "doc_01", operation: "selection", selection: .init(start: 4, end: 9))
            Task { [weak self] in _ = try? await self?.store.sendCollaborationUpdate(body) }
        }
        shareSheet.onDismiss = { [weak self] in self?.setShareSheetVisible(false) }
        shareSheet.onGrantShare = { [weak self] workspaceID, userID, role in
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.store.shareRemoteWorkspace(workspaceID: workspaceID, userID: userID, role: role)
                    self.shareSheet.configure(state: self.store.state)
                } catch {
                    self.bannerView.configure(text: error.localizedDescription, isDanger: true, dismissible: true)
                    self.bannerView.isHidden = false
                    self.bannerHeightConstraint?.constant = 36
                }
            }
        }
        shareSheet.onRevokeShare = { [weak self] workspaceID, userID in
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.store.revokeWorkspaceShare(workspaceID: workspaceID, userID: userID)
                    self.shareSheet.configure(state: self.store.state)
                } catch {
                    self.bannerView.configure(text: error.localizedDescription, isDanger: true, dismissible: true)
                    self.bannerView.isHidden = false
                    self.bannerHeightConstraint?.constant = 36
                }
            }
        }
    }

    private func startObserving() {
        observationTask = Task { [weak self, store] in
            for await snapshot in ObservationStream({ store.state }) {
                guard let self else { return }
                self.render(snapshot)
            }
        }.owned()
    }

    private func render(_ state: CollabState) {
        stageHeader.update(state: state)
        if !shareSheet.isHidden { shareSheet.configure(state: state) }

        let workspace = state.selectedWorkspace
        let channel = state.selectedChannel
        let isRevoked = workspace?.isRevoked == true

        if let revoked = state.revokedBanner {
            bannerView.configure(text: revoked, isDanger: true, dismissible: false)
            bannerView.isHidden = false
            bannerHeightConstraint?.constant = 36
        } else if let error = state.lastError {
            bannerView.configure(text: error, isDanger: true, dismissible: true)
            bannerView.isHidden = false
            bannerHeightConstraint?.constant = 36
        } else if case let .reconnecting(attempt, _) = state.connectionState {
            bannerView.configure(text: "\(CollabStrings.statusReconnecting) (#\(attempt))", isDanger: false, dismissible: false)
            bannerView.isHidden = false
            bannerHeightConstraint?.constant = 32
        } else {
            bannerView.isHidden = true
            bannerHeightConstraint?.constant = 0
        }

        let showsChiefBar = !isRevoked && state.chiefContextVisible && channel != nil
        chiefBarCollapsedHeight?.isActive = !showsChiefBar
        if showsChiefBar, let channel {
            let linked = state.linkedWorkspaces(for: channel)
            chiefBar.update(context: channel.resolvedChiefContext, linkedWorkspaces: linked, canCompose: workspace?.role.canAppend == true)
        } else {
            chiefBar.isHidden = true
        }

        composerView.update(channel: channel, thread: state.activeThread, role: workspace?.role, isRevoked: isRevoked)

        if isRevoked {
            timelineView.isHidden = true
            emptyStateView.isHidden = false
            emptyStateView.configure(
                symbolName: "lock.slash",
                title: CollabStrings.emptyTitleRevoked,
                body: CollabStrings.emptyBodyRevoked,
                buttonTitle: CollabStrings.backToPersonal,
                isDanger: true
            )
            emptyStateView.onPrimaryAction = { [weak self] in self?.store.openPersonalWorkspace(id: nil) }
        } else if workspace == nil || channel == nil {
            timelineView.isHidden = true
            emptyStateView.isHidden = false
            let canShare = !state.privateRemoteWorkspaces.isEmpty
            emptyStateView.configure(
                symbolName: "number",
                title: CollabStrings.emptyTitleNoWorkspaces,
                body: CollabStrings.emptyBodyNoWorkspaces,
                buttonTitle: canShare ? CollabStrings.shareRemoteWorkspace : CollabStrings.backToPersonal,
                isDanger: false
            )
            emptyStateView.onPrimaryAction = { [weak self] in
                if canShare { self?.setShareSheetVisible(true) } else { self?.store.openPersonalWorkspace(id: nil) }
            }
        } else {
            let visible = state.visibleStageEvents
            let hasMore = state.activeChannelKey.flatMap { state.hasMoreByChannel[$0] } ?? false
            if visible.isEmpty {
                timelineView.isHidden = true
                emptyStateView.isHidden = false
                emptyStateView.configure(
                    symbolName: "bubble.left.and.bubble.right",
                    title: CollabStrings.emptyTitleNoMessages,
                    body: CollabStrings.emptyBodyNoMessages,
                    buttonTitle: nil,
                    isDanger: false
                )
            } else {
                emptyStateView.isHidden = true
                timelineView.isHidden = false
                timelineView.update(events: visible, hasMore: hasMore)
            }
        }
        applyTheme()
    }

    private func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = Palette.surfaceBackground.cgColor
            headerDivider.layer?.backgroundColor = Palette.separator.cgColor
            stageHeader.applyTheme()
            bannerView.applyTheme()
            chiefBar.applyTheme()
            timelineView.applyTheme()
            emptyStateView.applyTheme()
            composerView.applyTheme()
            shareSheet.applyTheme()
        }
    }
}
