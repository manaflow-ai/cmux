public import AppKit
public import CmuxNextDesign
public import CmuxNextPalette
public import CmuxNextSettings
public import CmuxNextSidebar
public import Foundation

/// Primary-sidebar & Dock integration hooks on `CollabHost` (strictly no-op when `labs.teamsCollab` is off).
extension CollabHost {
    /// Unread count contributed to the macOS Dock tile (strictly 0 when disabled or in Quiet Channels variant).
    public var dockUnreadCount: Int {
        guard isEnabled, store.state.isEnabled, store.state.sidebarVariant.contributesDockUnreadCount else { return 0 }
        return store.state.totalUnreadCount
    }

    /// Prepends the blended Project Channels tree section ahead of private local sections when enabled; untouched when off.
    public func prependSidebarSections(to sections: [SidebarSection]) -> [SidebarSection] {
        guard isEnabled, store.state.isEnabled else { return sections }
        return CollabSidebarProjection.project(state: store.state).sections + sections
    }

    /// Item metadata for threads and linked remote workspaces inside the primary sidebar tree (empty when off).
    public func sidebarItemInfos() -> [LayoutItemID: SidebarItemInfo] {
        guard isEnabled, store.state.isEnabled else { return [:] }
        return CollabSidebarProjection.project(state: store.state).itemInfos
    }

    /// Selected sidebar item while the main area displays a project channel or thread chat (nil when showing panes or off).
    public func selectedSidebarItem(isShowingCollabPage: Bool) -> SidebarItem? {
        guard isEnabled, store.state.isEnabled else { return nil }
        return CollabSidebarProjection.project(state: store.state, isShowingCollabPage: isShowingCollabPage).selectedItem
    }

    /// Handles primary-sidebar intents targeted at project channels (expand/collapse & channel click -> Chief chat).
    /// Returns false for all non-collab rows so local workspaces, groups, and drags behave 100% natively.
    public func handleSidebarIntent(_ intent: SidebarIntent) -> Bool {
        guard isEnabled, store.state.isEnabled else { return false }
        switch intent {
        case let .toggleCollapse(.group(groupID)):
            guard case let .channel(workspaceID, channelID)? = CollabSidebarIDs.parseGroup(groupID) else { return false }
            store.toggleChannelExpanded(workspaceID: workspaceID, channelID: channelID)
            notifySidebarsChanged()
            return true
        case let .openGroup(groupID):
            guard case let .channel(workspaceID, channelID)? = CollabSidebarIDs.parseGroup(groupID) else { return false }
            showPage()
            Task { [weak self] in
                await self?.store.openChannel(workspaceID: workspaceID, channelID: channelID)
                self?.notifySidebarsChanged()
            }
            return true
        default:
            return false
        }
    }

    /// Handles primary-sidebar item clicks on threads (opens thread in Channel Chief stage) and linked remote workspaces
    /// (opens existing cmux panes). Returns false for all non-collab items.
    public func activateSidebarItem(_ id: LayoutItemID) -> Bool {
        guard isEnabled, store.state.isEnabled, let target = CollabSidebarIDs.parseItem(id) else { return false }
        switch target {
        case let .thread(workspaceID, channelID, threadID):
            showPage()
            Task { [weak self] in
                await self?.store.openThread(workspaceID: workspaceID, channelID: channelID, threadID: threadID)
                self?.notifySidebarsChanged()
            }
            return true
        case let .linkedWorkspace(_, _, remoteWorkspaceID):
            let opened = store.openLinkedWorkspace(id: remoteWorkspaceID)
            if !opened { showPage() }
            notifySidebarsChanged()
            return true
        case .shareFirstRemoteWorkspace:
            showPage()
            setShareSheetVisible(true)
            return true
        case .channel:
            return false
        }
    }

    /// Mounts the compact Team Switcher header (`SidebarView.headerAccessory`, height 0 when off) and registers a
    /// live refresh callback for this window's primary sidebar.
    public func attachSidebar(
        sidebarView: SidebarView,
        onRefresh: @escaping @MainActor () -> Void
    ) {
        let header = CollabSidebarTeamHeaderView()
        header.onSelectTeam = { [weak self] teamID in
            Task { [weak self] in
                await self?.store.selectTeam(id: teamID)
                self?.notifySidebarsChanged()
            }
        }
        header.onShareRemoteWorkspace = { [weak self] in
            self?.showPage()
            self?.setShareSheetVisible(true)
        }
        header.onRefresh = { [weak self] in
            Task { [weak self] in
                await self?.store.refresh()
                self?.notifySidebarsChanged()
            }
        }
        header.update(state: store.state)
        sidebarView.headerAccessory = header
        registerSidebarBinding(header: header, sidebarView: sidebarView, onRefresh: onRefresh)
    }

    /// Native `⌘⇧P` Command Palette provider exposing `Teams & Channels…` (searchable even while Off).
    public func makePaletteProvider() -> CollabPaletteProvider {
        CollabPaletteProvider(
            currentVariant: { [weak self] in self?.persistedVariant ?? .off },
            onPreview: { [weak self] variant in self?.setPreviewVariant(variant) },
            onSelect: { [weak self] variant in self?.selectVariant(variant) }
        )
    }

    /// Live in-memory visual preview for `⌘⇧P → Teams & Channels…` highlight movement; nil reverts cleanly on Escape.
    /// Never writes settings and never enables networking while persisted state is `.off`.
    public func setPreviewVariant(_ variant: CollabSidebarVariant?) {
        guard previewVariant != variant else { return }
        previewVariant = variant
        guard persistedVariant.isEnabled else { return }
        store.setSidebarVariant(activeVariant)
        notifySidebarsChanged()
    }

    /// Applies `variant` immediately and persists it to `cmux.json` (`labs.teamsCollabStyle` + `labs.teamsCollab`)
    /// while preserving `labs.teamsCollabURL` and all existing user data.
    public func selectVariant(_ variant: CollabSidebarVariant) {
        Task { [weak self] in
            await self?.commitVariant(variant)
        }
    }

    /// Applies `variant` and awaits atomic settings persistence via `SettingsController`.
    public func commitVariant(_ variant: CollabSidebarVariant) async {
        previewVariant = nil
        debugVariantOverride = nil
        debugEnabledOverride = nil
        variantWriteToken += 1
        let token = variantWriteToken
        pendingVariant = (token, variant)
        let wasEnabled = store.state.isEnabled
        store.setSidebarVariant(variant)
        if !variant.isEnabled {
            callbacks.leaveTopPage()
        }
        notifySidebarsChanged()
        if let settings = callbacks.settings() {
            do {
                try await settings.setSettings([
                    (CmuxConfigSnapshot.teamsCollabStylePath, .string(variant.rawValue)),
                    (CmuxConfigSnapshot.teamsCollabPath, .bool(variant.isEnabled)),
                ], by: .user)
            } catch {
                // Revert optimistic pending state if the write was refused (e.g. managed policy).
            }
        }
        if pendingVariant?.token == token {
            pendingVariant = nil
            store.setSidebarVariant(activeVariant)
            notifySidebarsChanged()
        }
        if activeVariant.isEnabled && !wasEnabled {
            await store.refresh()
        }
    }
}
