#if os(iOS)
import CmuxMobileShellModel

extension WorkspaceShellView {
    /// The workspace scene storage remembers, so a relaunch after iOS ended
    /// the suspended app reopens it.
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
        usesCompactStack ? compactNavigationPath.last : splitDetailWorkspaceID
    }
}
#endif
