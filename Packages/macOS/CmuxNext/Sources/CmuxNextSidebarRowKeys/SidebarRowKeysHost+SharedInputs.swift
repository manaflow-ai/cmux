public import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextWorkspaceNaming

/// The list of the values every row reads (`SidebarSharedRowInputs`: one observation a source, a change maps all
/// rows once), read off the composition root.
extension SidebarRowKeysHost {
    /// Starts the one observer of the values every row reads: called by each window's sidebar before its first pass
    /// (it reads the Home service, which launch makes late), started once.
    public func observeSharedRowInputs() {
        guard !sharedRowInputs.isStarted else { return }
        sharedRowInputs.follow([
            .init("CloudFrontedChats") { [weak self] in _ = self?.frontedChats.workspaceIDs },
            .init("DesignSettings") {
                let design = DesignSettings.shared
                _ = (design.statusBehavior, design.statusIndicator.honoredStyleSources, design.sidebarSections)
            },
            .init("SidebarTunables") {
                _ = (SidebarTunables.laneStatus.value, SidebarTunables.rowStatus.value, SidebarTunables.nowLine.value)
                _ = (SidebarTunables.laneFixture.value, SidebarTunables.subagentFixture.value, SidebarTunables.presenceDots.value)
                _ = WorkspaceAutoNameTunables.variant.value
            },
            .init("HarnessIconBook.icons") { [weak self] in _ = self?.harnessIcons.icons },
            .init("TabFaviconStore") { [weak self] in _ = (self?.favicons.revision, self?.favicons.kept.revision) },
            .init("BrowserProfileService.book") { [weak self] in self?.readRowBrowserProfiles() },
            .init("MachineRegistry") { [weak self] in
                guard let self else { return }
                readRowMachines()
                for daemon in rowDaemons { _ = daemon.store.identity }
            },
            .init("HomeService") { [weak self] in self?.readRowHome() },
            settingsRowInput,
        ])
    }

    /// The settings controller is a plain property set after launch: every row reads the new controller's snapshot.
    public var settingsRowInput: SidebarSharedRowInputs.Source {
        .init("SettingsController.snapshot") { [weak self] in _ = self?.settings?.snapshot }
    }
}
