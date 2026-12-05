import Bonsplit
import CmuxWorkspaces
import Foundation

extension Workspace {
    /// Creates an Android Emulator tab in an existing pane.
    ///
    /// - Parameter avdID: AVD to attach to or boot; nil shows the device picker.
    @discardableResult
    func newAndroidEmulatorSurface(
        inPane paneId: PaneID,
        avdID: String? = nil,
        focus: Bool? = nil,
        targetIndex: Int? = nil
    ) -> AndroidEmulatorPanel? {
        // Check admission before constructing the panel: building it starts emulator work.
        guard !isRetiredFromOwningTabManager, !isRemoteTmuxMirror else { return nil }
        return insertAndroidEmulatorPanel(AndroidEmulatorPanel(avdID: avdID), inPane: paneId, focus: focus, targetIndex: targetIndex)
    }

    /// Adds an already-constructed Android Emulator panel as a tab in `paneId`.
    func insertAndroidEmulatorPanel(
        _ panel: AndroidEmulatorPanel,
        inPane paneId: PaneID,
        focus: Bool?,
        targetIndex: Int?
    ) -> AndroidEmulatorPanel? {
        guard !isRetiredFromOwningTabManager, !isRemoteTmuxMirror else {
            panel.close()
            return nil
        }
        let shouldFocus = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalInputTarget()?.panel.hostedView
        panels[panel.id] = panel
        panelTitles[panel.id] = panel.displayTitle

        guard let tabId = bonsplitController.createTab(
            title: panel.displayTitle,
            icon: panel.displayIcon,
            kind: SurfaceKind.androidEmulator.rawValue,
            isDirty: false,
            isLoading: false,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: panel.id)
            panelTitles.removeValue(forKey: panel.id)
            panel.close()
            return nil
        }

        bindSurface(tabId, toPanelId: panel.id)
        if let targetIndex {
            _ = bonsplitController.reorderTab(tabId, toIndex: targetIndex)
        }
        observeAndroidEmulatorTitle(panel)
        publishCmuxSurfaceCreated(
            panel.id,
            paneId: paneId,
            kind: Self.cmuxEventSurfaceKind(panel),
            origin: "android_emulator_tab",
            focused: shouldFocus
        )

        if shouldFocus {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(tabId)
            applyTabSelection(tabId: tabId, inPane: paneId)
        } else if let previousFocusedPanelId {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: panel.id,
                previousHostedView: previousHostedView
            )
        }
        return panel
    }

    /// Keeps the tab title in step with the device name, which is only known after the
    /// picker choice or the connection. Re-arms itself until the panel leaves the workspace.
    private func observeAndroidEmulatorTitle(_ panel: AndroidEmulatorPanel) {
        withObservationTracking {
            _ = panel.displayTitle
        } onChange: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, let panel, !panel.isClosed, self.panels[panel.id] != nil else { return }
                _ = self.updatePanelTitle(panelId: panel.id, title: panel.displayTitle)
                self.observeAndroidEmulatorTitle(panel)
            }
        }
    }

    /// Creates an Android Emulator in a new split beside `panelId`.
    @discardableResult
    func newAndroidEmulatorSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        avdID: String? = nil,
        focus: Bool = true,
        initialDividerPosition: CGFloat? = nil
    ) -> AndroidEmulatorPanel? {
        guard !isRetiredFromOwningTabManager,
              !isRemoteTmuxMirror,
              let sourceTabId = surfaceIdFromPanelId(panelId),
              let sourcePaneId = bonsplitController.allPaneIds.first(where: { paneId in
                  bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == sourceTabId })
              }),
              admitsSplitSpacePreflight(
                  splitting: sourcePaneId,
                  orientation: orientation,
                  dividerPosition: initialDividerPosition
              ) else {
            return nil
        }

        let panel = AndroidEmulatorPanel(avdID: avdID)
        panels[panel.id] = panel
        panelTitles[panel.id] = panel.displayTitle
        let tab = Bonsplit.Tab(
            title: panel.displayTitle,
            icon: panel.displayIcon,
            kind: SurfaceKind.androidEmulator.rawValue,
            isDirty: false,
            isLoading: false,
            isPinned: false
        )
        bindSurface(tab.id, toPanelId: panel.id)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalInputTarget()?.panel.hostedView

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard let newPaneId = withSplitSpaceDividerPosition(initialDividerPosition, {
            bonsplitController.splitPane(
                sourcePaneId,
                orientation: orientation,
                withTab: tab,
                insertFirst: insertFirst,
                initialDividerPosition: initialDividerPosition
            )
        }) else {
            removeSurfaceMapping(forSurfaceId: tab.id)
            panels.removeValue(forKey: panel.id)
            panelTitles.removeValue(forKey: panel.id)
            panel.close()
            return nil
        }

        observeAndroidEmulatorTitle(panel)
        publishCmuxSplitCreated(
            newPaneId,
            sourcePaneId: sourcePaneId,
            orientation: orientation,
            surfaceId: panel.id,
            kind: Self.cmuxEventSurfaceKind(panel),
            origin: "android_emulator_split",
            focused: focus
        )

        if focus {
            suppressReparentFocusUntilLayoutFollowUp(
                previousHostedView,
                reason: "workspace.androidEmulatorSplitReparent"
            )
            focusPanel(panel.id, previousHostedView: previousHostedView)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: panel.id,
                previousHostedView: previousHostedView
            )
        }
        return panel
    }

    /// Opens an Android Emulator in a right split beside `besidePanelId` (default: the focused
    /// surface), falling back to a tab in the focused pane.
    @discardableResult
    func openAndroidEmulatorBesideFocusedSurface(
        avdID: String? = nil,
        besidePanelId: UUID? = nil,
        focus: Bool = true
    ) -> AndroidEmulatorPanel? {
        if let sourceId = besidePanelId ?? focusedPanelId,
           let panel = newAndroidEmulatorSplit(from: sourceId, orientation: .horizontal, avdID: avdID, focus: focus) {
            return panel
        }
        guard let paneId = bonsplitController.focusedPaneId ?? bonsplitController.allPaneIds.first else { return nil }
        return newAndroidEmulatorSurface(inPane: paneId, avdID: avdID, focus: focus)
    }
}
