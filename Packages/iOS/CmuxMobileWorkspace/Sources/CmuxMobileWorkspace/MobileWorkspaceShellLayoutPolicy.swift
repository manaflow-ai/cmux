public import SwiftUI

/// Pure layout policy deciding whether the workspace shell uses the compact
/// (stacked) navigation style based on the current size classes.
public struct MobileWorkspaceShellLayoutPolicy {
    private init() {}

    /// Whether the shell should use a compact, stacked navigation layout.
    /// - Parameters:
    ///   - horizontalSizeClass: The current horizontal size class.
    ///   - verticalSizeClass: The current vertical size class.
    /// - Returns: `true` when either dimension is compact.
    public static func usesCompactStack(
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        horizontalSizeClass == .compact || verticalSizeClass == .compact
    }

    /// Whether the split layout's sidebar, rather than the system tab bar,
    /// hosts the top-level destinations.
    ///
    /// iPadOS draws the tab bar at the top of the screen, clear of the
    /// workspace detail. A regular-width iPhone (the unfolded iPhone Duo inner
    /// screen reports regular × regular) draws it at the bottom across both
    /// columns, over the detail's bottom controls, so the sidebar takes over.
    /// - Parameters:
    ///   - usesCompactStack: Whether the shell uses the compact stack layout.
    ///   - isPhoneIdiom: Whether the device uses the phone interface idiom.
    /// - Returns: `true` for the split layout on a phone.
    public static func hostsSplitDestinationsInSidebar(
        usesCompactStack: Bool,
        isPhoneIdiom: Bool
    ) -> Bool {
        !usesCompactStack && isPhoneIdiom
    }

    /// The `UserDefaults` key holding whether the phone split sidebar was
    /// last hidden.
    public static let splitSidebarHiddenStorageKey = "cmux.workspaces.splitSidebarHidden"

    /// The column visibility a phone split layout opens with, so a relaunch or
    /// a resume after the system ended the app puts the sidebar back the way
    /// the user left it.
    /// - Parameter sidebarWasHidden: The remembered sidebar state.
    /// - Returns: `.detailOnly` when the sidebar was hidden, else `.all`.
    public static func restoredSplitColumnVisibility(
        sidebarWasHidden: Bool
    ) -> NavigationSplitViewVisibility {
        sidebarWasHidden ? .detailOnly : .all
    }

    /// The column visibility a phone split layout opens with on launch.
    ///
    /// With no workspace picked yet the sidebar's list is the only useful
    /// content, so it stays shown; the remembered state takes over once the
    /// user picks a workspace.
    /// - Parameters:
    ///   - sidebarWasHidden: The remembered sidebar state.
    ///   - hasSelectedWorkspace: Whether a workspace is already picked.
    /// - Returns: `.all` until a workspace is picked, then the restored state.
    public static func launchSplitColumnVisibility(
        sidebarWasHidden: Bool,
        hasSelectedWorkspace: Bool
    ) -> NavigationSplitViewVisibility {
        guard hasSelectedWorkspace else { return .all }
        return restoredSplitColumnVisibility(sidebarWasHidden: sidebarWasHidden)
    }

    /// Whether the phone split detail shows the first workspace when none is
    /// picked. The phone opens on the list instead, like the compact layout.
    /// - Parameter hostsSplitDestinationsInSidebar: Whether this is the phone split layout.
    /// - Returns: `false` for the phone split layout.
    public static func splitDetailFallsBackToFirstWorkspace(
        hostsSplitDestinationsInSidebar: Bool
    ) -> Bool {
        !hostsSplitDestinationsInSidebar
    }

    /// Whether a launch keeps the phone split detail empty until the user
    /// picks a workspace. The store selects one on its own (the first cached
    /// row, then the Mac's focused workspace once the list arrives); a phone
    /// opens on the workspace list instead, in every orientation. A pending
    /// deep link (a notification tap) keeps its target.
    /// - Parameters:
    ///   - isPhoneIdiom: Whether the device is a phone.
    ///   - hasPendingDeeplink: Whether a deep link is waiting to open a workspace.
    /// - Returns: `true` when the phone should start on the list.
    public static func launchAwaitsWorkspacePick(
        isPhoneIdiom: Bool,
        hasPendingDeeplink: Bool
    ) -> Bool {
        isPhoneIdiom && !hasPendingDeeplink
    }

    /// The workspace a phone carries into the stack when the split layout
    /// gives way to it (folding an iPhone Duo).
    ///
    /// Only a split detail the user has seen carries over. While the detail
    /// waits for the launch's first pick the store may already hold its own
    /// selection, which the user never opened, so the stack stays on the list.
    /// - Parameters:
    ///   - hasPresentedSplitDetail: Whether the split layout was shown this launch.
    ///   - splitDetailAwaitsWorkspacePick: Whether the split detail still waits for the launch's first pick.
    ///   - selectedWorkspaceID: The store's selected workspace.
    /// - Returns: The workspace to push onto the stack, or `nil` to stay on the list.
    public static func workspaceCarriedIntoCompactStack<ID>(
        hasPresentedSplitDetail: Bool,
        splitDetailAwaitsWorkspacePick: Bool,
        selectedWorkspaceID: ID?
    ) -> ID? {
        guard hasPresentedSplitDetail, !splitDetailAwaitsWorkspacePick else { return nil }
        return selectedWorkspaceID
    }

    /// The compact stack's path after the shell changes layout, or `nil` to
    /// keep it.
    ///
    /// Only a change from the split to the stack replaces the path: with the
    /// workspace the split detail carried, or with the list when it carried
    /// none, so a route left from an earlier fold can't come back.
    /// - Parameters:
    ///   - wasCompact: Whether the shell showed the stack before the change.
    ///   - isCompact: Whether the shell shows the stack now.
    ///   - carriedWorkspaceID: The workspace the split detail carries, from
    ///     ``workspaceCarriedIntoCompactStack(hasPresentedSplitDetail:splitDetailAwaitsWorkspacePick:selectedWorkspaceID:)``.
    /// - Returns: The stack's new path, or `nil` to leave it as it is.
    public static func compactStackPathAfterLayoutChange<ID>(
        wasCompact: Bool,
        isCompact: Bool,
        carriedWorkspaceID: ID?
    ) -> [ID]? {
        guard isCompact, !wasCompact else { return nil }
        return carriedWorkspaceID.map { [$0] } ?? []
    }

    /// Whether the store's selection ends the launch's wait for a pick
    /// after a create started during it.
    ///
    /// The create counts as the pick only once the store selects a workspace
    /// that didn't exist when the create started, so the detail never shows
    /// the store's earlier selection, and a failed create leaves the list.
    /// - Parameters:
    ///   - selectedWorkspaceID: The store's selected workspace.
    ///   - workspaceIDsBeforeCreate: The workspaces when the create started,
    ///     or `nil` when no create is pending.
    /// - Returns: `true` when the selection is the created workspace.
    public static func selectionEndsLaunchWaitForCreate<ID: Hashable>(
        selectedWorkspaceID: ID?,
        workspaceIDsBeforeCreate: Set<ID>?
    ) -> Bool {
        guard let workspaceIDsBeforeCreate, let selectedWorkspaceID else { return false }
        return !workspaceIDsBeforeCreate.contains(selectedWorkspaceID)
    }

    /// The scene-storage key holding the workspace open when the scene was
    /// last saved.
    public static let openWorkspaceSceneStorageKey = "cmux.workspaces.openWorkspaceID"

    /// The workspace a launch reopens instead of starting on the list.
    ///
    /// iOS keeps scene storage when it ends a suspended app and drops it when
    /// the user closes the app from the switcher, so a relaunch the user
    /// didn't ask for comes back to the workspace they had open, while a
    /// fresh launch starts on the list. A pending deep link keeps its target.
    /// - Parameters:
    ///   - sceneOpenWorkspaceID: The stored workspace ID, empty when none was open.
    ///   - hasPendingDeeplink: Whether a deep link is waiting to open a workspace.
    /// - Returns: The workspace ID to reopen, or `nil`.
    public static func launchRestoredWorkspaceID(
        sceneOpenWorkspaceID: String,
        hasPendingDeeplink: Bool
    ) -> String? {
        guard !sceneOpenWorkspaceID.isEmpty, !hasPendingDeeplink else { return nil }
        return sceneOpenWorkspaceID
    }

    /// The column visibility the split keeps while the shell shows the
    /// compact stack (a folded iPhone Duo).
    ///
    /// A phone split that reappears with its sidebar already shown can lay
    /// the sidebar over the detail: UIKit does so after an iPhone Duo unfolds
    /// upright, hiding the detail's title and controls. Reopening from
    /// `.automatic` takes the launch path, which restores the remembered
    /// sidebar state with both columns side by side. iPad keeps its state.
    /// - Parameters:
    ///   - visibility: The split's current column visibility.
    ///   - isPhoneIdiom: Whether the device is a phone.
    /// - Returns: The visibility the split reopens from.
    public static func splitColumnVisibilityWhileCompactStack(
        _ visibility: NavigationSplitViewVisibility,
        isPhoneIdiom: Bool
    ) -> NavigationSplitViewVisibility {
        isPhoneIdiom ? .automatic : visibility
    }

    /// Whether a column visibility hides the phone split sidebar.
    ///
    /// The split opens on an explicit visibility (see
    /// ``restoredSplitColumnVisibility(sidebarWasHidden:)``), so every later
    /// change is a shown or hidden choice. `.automatic` is not ruled out here
    /// because this type's equality reports it equal to `.detailOnly`.
    /// - Parameter visibility: The split view's column visibility.
    /// - Returns: `false` when the sidebar column is shown.
    public static func splitSidebarIsHidden(
        _ visibility: NavigationSplitViewVisibility
    ) -> Bool {
        !(visibility == .all || visibility == .doubleColumn)
    }
}
