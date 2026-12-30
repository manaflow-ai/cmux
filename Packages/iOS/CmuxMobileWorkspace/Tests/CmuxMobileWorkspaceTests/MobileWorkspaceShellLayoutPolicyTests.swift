import SwiftUI
import Testing

@testable import CmuxMobileWorkspace

@Suite struct MobileWorkspaceShellLayoutPolicyTests {
    @Test func compactHeightUsesStackWorkspaceNavigation() {
        #expect(
            MobileWorkspaceShellLayoutPolicy.usesCompactStack(
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact
            )
        )
        #expect(
            MobileWorkspaceShellLayoutPolicy.usesCompactStack(
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.usesCompactStack(
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular
            )
        )
    }

    @Test func regularWidthPhoneHostsSplitDestinationsInSidebar() {
        #expect(
            MobileWorkspaceShellLayoutPolicy.hostsSplitDestinationsInSidebar(
                usesCompactStack: false,
                isPhoneIdiom: true
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.hostsSplitDestinationsInSidebar(
                usesCompactStack: false,
                isPhoneIdiom: false
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.hostsSplitDestinationsInSidebar(
                usesCompactStack: true,
                isPhoneIdiom: true
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.hostsSplitDestinationsInSidebar(
                usesCompactStack: true,
                isPhoneIdiom: false
            )
        )
    }

    @Test func splitSidebarReopensTheWayItWasLeft() {
        #expect(
            MobileWorkspaceShellLayoutPolicy.restoredSplitColumnVisibility(sidebarWasHidden: true)
                == .detailOnly
        )
        #expect(
            MobileWorkspaceShellLayoutPolicy.restoredSplitColumnVisibility(sidebarWasHidden: false)
                == .all
        )
    }

    @Test func splitLaunchesOnTheListUntilAWorkspaceIsPicked() {
        #expect(
            MobileWorkspaceShellLayoutPolicy.launchSplitColumnVisibility(
                sidebarWasHidden: true,
                hasSelectedWorkspace: false
            ) == .all
        )
        #expect(
            MobileWorkspaceShellLayoutPolicy.launchSplitColumnVisibility(
                sidebarWasHidden: true,
                hasSelectedWorkspace: true
            ) == .detailOnly
        )
        #expect(
            MobileWorkspaceShellLayoutPolicy.launchSplitColumnVisibility(
                sidebarWasHidden: false,
                hasSelectedWorkspace: true
            ) == .all
        )
    }

    @Test func onlyThePadSplitOpensTheFirstWorkspace() {
        #expect(
            !MobileWorkspaceShellLayoutPolicy.splitDetailFallsBackToFirstWorkspace(
                hostsSplitDestinationsInSidebar: true
            )
        )
        #expect(
            MobileWorkspaceShellLayoutPolicy.splitDetailFallsBackToFirstWorkspace(
                hostsSplitDestinationsInSidebar: false
            )
        )
    }

    @Test func phoneLaunchStartsOnTheListUnlessADeepLinkIsWaiting() {
        #expect(
            MobileWorkspaceShellLayoutPolicy.launchAwaitsWorkspacePick(
                isPhoneIdiom: true,
                hasPendingDeeplink: false
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.launchAwaitsWorkspacePick(
                isPhoneIdiom: true,
                hasPendingDeeplink: true
            )
        )
        #expect(
            !MobileWorkspaceShellLayoutPolicy.launchAwaitsWorkspacePick(
                isPhoneIdiom: false,
                hasPendingDeeplink: false
            )
        )
    }

    @Test func relaunchAfterTheSystemEndedTheAppReopensTheWorkspace() {
        typealias Policy = MobileWorkspaceShellLayoutPolicy
        #expect(Policy.launchRestoredWorkspaceID(sceneOpenWorkspaceID: "ws-1", hasPendingDeeplink: false) == "ws-1")
        // Nothing was open, or the user closed the app: start on the list.
        #expect(Policy.launchRestoredWorkspaceID(sceneOpenWorkspaceID: "", hasPendingDeeplink: false) == nil)
        // A notification tap opens its own workspace.
        #expect(Policy.launchRestoredWorkspaceID(sceneOpenWorkspaceID: "ws-1", hasPendingDeeplink: true) == nil)
    }

    @Test func onlyTheSidebarColumnCountsAsShown() {
        #expect(MobileWorkspaceShellLayoutPolicy.splitSidebarIsHidden(.detailOnly))
        #expect(!MobileWorkspaceShellLayoutPolicy.splitSidebarIsHidden(.all))
        #expect(!MobileWorkspaceShellLayoutPolicy.splitSidebarIsHidden(.doubleColumn))
    }

    /// Folding a Duo before any pick must not open the workspace the store
    /// picked on its own (the first cached row), which the user never saw.
    @Test func foldCarriesOnlyTheWorkspaceTheSplitDetailShowed() {
        typealias Policy = MobileWorkspaceShellLayoutPolicy
        #expect(
            Policy.workspaceCarriedIntoCompactStack(
                hasPresentedSplitDetail: true,
                splitDetailAwaitsWorkspacePick: true,
                selectedWorkspaceID: "ws-cached"
            ) == nil
        )
        #expect(
            Policy.workspaceCarriedIntoCompactStack(
                hasPresentedSplitDetail: true,
                splitDetailAwaitsWorkspacePick: false,
                selectedWorkspaceID: "ws-1"
            ) == "ws-1"
        )
        #expect(
            Policy.workspaceCarriedIntoCompactStack(
                hasPresentedSplitDetail: false,
                splitDetailAwaitsWorkspacePick: false,
                selectedWorkspaceID: "ws-1"
            ) == nil
        )
        #expect(
            Policy.workspaceCarriedIntoCompactStack(
                hasPresentedSplitDetail: true,
                splitDetailAwaitsWorkspacePick: false,
                selectedWorkspaceID: String?.none
            ) == nil
        )
    }

    /// Unfolding while the stack is off screen can leave its old route
    /// behind (the workspace may since have been closed). A fold that
    /// carries nothing must start the stack on the list, not on that route.
    @Test func foldReplacesTheStackPathEvenWhenNothingIsCarried() {
        typealias Policy = MobileWorkspaceShellLayoutPolicy
        #expect(Policy.compactStackPathAfterLayoutChange(wasCompact: false, isCompact: true, carriedWorkspaceID: "ws-1") == ["ws-1"])
        #expect(Policy.compactStackPathAfterLayoutChange(wasCompact: false, isCompact: true, carriedWorkspaceID: String?.none) == [])
        // A launch in the stack layout and an unfold keep the path.
        #expect(Policy.compactStackPathAfterLayoutChange(wasCompact: true, isCompact: true, carriedWorkspaceID: String?.none) == nil)
        #expect(Policy.compactStackPathAfterLayoutChange(wasCompact: true, isCompact: false, carriedWorkspaceID: String?.none) == nil)
    }

    /// Creating a workspace from the launch list must not open the store's
    /// earlier selection while the create runs, nor after it fails.
    @Test func onlyTheCreatedWorkspaceEndsTheLaunchWait() {
        typealias Policy = MobileWorkspaceShellLayoutPolicy
        let before: Set<String> = ["ws-old"]
        #expect(!Policy.selectionEndsLaunchWaitForCreate(selectedWorkspaceID: "ws-old", workspaceIDsBeforeCreate: before))
        #expect(!Policy.selectionEndsLaunchWaitForCreate(selectedWorkspaceID: String?.none, workspaceIDsBeforeCreate: before))
        #expect(Policy.selectionEndsLaunchWaitForCreate(selectedWorkspaceID: "ws-new", workspaceIDsBeforeCreate: before))
        #expect(!Policy.selectionEndsLaunchWaitForCreate(selectedWorkspaceID: "ws-new", workspaceIDsBeforeCreate: nil))
    }

    /// A phone split that comes back with its sidebar already shown can open
    /// with the sidebar over the detail: after an iPhone Duo folds and unfolds
    /// upright, UIKit lays the 380 pt sidebar over the 669 pt window's detail,
    /// hiding its title and controls. Reopening from `.automatic`, the way a
    /// launch does, puts the columns side by side.
    @Test func foldedPhoneSplitReopensLikeALaunch() throws {
        typealias Policy = MobileWorkspaceShellLayoutPolicy
        // `==` treats `.automatic` as `.doubleColumn`; the encoded value keeps
        // the automatic flag, so compare that instead.
        func encoded(_ visibility: NavigationSplitViewVisibility) throws -> Data {
            try JSONEncoder().encode(visibility)
        }
        #expect(try encoded(Policy.splitColumnVisibilityWhileCompactStack(.all, isPhoneIdiom: true)) == encoded(.automatic))
        #expect(try encoded(Policy.splitColumnVisibilityWhileCompactStack(.all, isPhoneIdiom: false)) == encoded(.all))
        #expect(try encoded(Policy.splitColumnVisibilityWhileCompactStack(.doubleColumn, isPhoneIdiom: false)) == encoded(.doubleColumn))
    }
}
