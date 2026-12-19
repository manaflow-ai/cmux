#if os(iOS)
import CmuxMobileShellModel

extension WorkspaceShellView {
    /// The workspace scene storage remembers, so a relaunch after iOS ended
    /// the suspended app reopens it: the one on screen in the current tab.
    /// Tabs that show no workspace keep the workspace list's.
    static func rememberedOpenWorkspaceID(
        selectedPrimaryTab: MobilePrimaryTab,
        searchScope: MobilePrimarySearchScope,
        usesCompactStack: Bool,
        splitDetailWorkspaceID: MobileWorkspacePreview.ID?,
        compactNavigationPath: [MobileWorkspacePreview.ID],
        notificationNavigationPath: [MobileWorkspacePreview.ID],
        workspaceSearchNavigationPath: [MobileWorkspacePreview.ID],
        notificationSearchNavigationPath: [MobileWorkspacePreview.ID],
        feedNavigationPath: [MobileWorkspacePreview.ID]
    ) -> MobileWorkspacePreview.ID? {
        guard usesCompactStack else { return splitDetailWorkspaceID }
        return visibleSimulatorStreamWorkspaceID(
            selectedPrimaryTab: selectedPrimaryTab,
            searchScope: searchScope,
            usesCompactStack: true,
            selectedWorkspaceID: splitDetailWorkspaceID,
            compactNavigationPath: compactNavigationPath,
            notificationNavigationPath: notificationNavigationPath,
            workspaceSearchNavigationPath: workspaceSearchNavigationPath,
            notificationSearchNavigationPath: notificationSearchNavigationPath,
            feedNavigationPath: feedNavigationPath
        ) ?? compactNavigationPath.last
    }
}
#endif
