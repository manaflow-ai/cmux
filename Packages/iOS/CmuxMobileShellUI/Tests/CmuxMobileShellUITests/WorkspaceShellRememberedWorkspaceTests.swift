#if os(iOS)
import CmuxMobileShellModel
import Testing
@testable import CmuxMobileShellUI

/// A relaunch after iOS ends the suspended app reopens the workspace scene
/// storage remembers, which must be the one the user was viewing, whichever
/// tab opened it.
@MainActor
struct WorkspaceShellRememberedWorkspaceTests {
    private func remembered(
        tab: MobilePrimaryTab,
        scope: MobilePrimarySearchScope = .workspaces,
        compact: Bool = true
    ) -> MobileWorkspacePreview.ID? {
        WorkspaceShellView.rememberedOpenWorkspaceID(
            selectedPrimaryTab: tab,
            searchScope: scope,
            usesCompactStack: compact,
            splitDetailWorkspaceID: "split-detail",
            compactNavigationPath: ["from-list"],
            notificationNavigationPath: ["from-notifications"],
            workspaceSearchNavigationPath: ["from-workspace-search"],
            notificationSearchNavigationPath: ["from-notification-search"],
            feedNavigationPath: ["from-feed"]
        )
    }

    @Test func compactStackRemembersTheWorkspaceOpenInTheCurrentTab() {
        #expect(remembered(tab: .feed) == "from-feed")
        #expect(remembered(tab: .notifications) == "from-notifications")
        #expect(remembered(tab: .search, scope: .workspaces) == "from-workspace-search")
        #expect(remembered(tab: .search, scope: .notifications) == "from-notification-search")
        #expect(remembered(tab: .workspaces) == "from-list")
    }

    @Test func tabsWithoutAWorkspaceKeepTheListsWorkspace() {
        #expect(remembered(tab: .cloud) == "from-list")
        #expect(remembered(tab: .home) == "from-list")
    }

    @Test func splitRemembersItsDetail() {
        #expect(remembered(tab: .feed, compact: false) == "split-detail")
    }
}
#endif
