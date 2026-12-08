public import CmuxNextSidebar
public import CmuxNextUpdater

/// Native AppKit update surfaces for the sidebar: the "Updated to Nightly" card (`.updated`), its
/// hover notes popover (`.updatedNotes`), and the staged "Restart to Update" card's hover highlights
/// popover (`.ready`). All three draw natively with zero web views.
public struct NativeUpdatedCard {
    public init() {}

    /// Makes the native sidebar update island for `kind`.
    /// - Parameters:
    ///   - relaunchedBehind: cmux relaunched behind another app after an automatic install.
    ///   - openOtherBuilds: opens the channels page (the Updated popover's Other builds link).
    @MainActor
    public static func island(_ kind: SidebarUpdateSurfaceKind, updater: UpdaterService?,
                              relaunchedBehind: @escaping @MainActor () -> Bool,
                              openOtherBuilds: @escaping @MainActor () -> Void) -> any SidebarSurfaceIsland {
        switch kind {
        case .updated:
            UpdatedCardIsland(updater: updater, relaunchedBehind: relaunchedBehind)
        case .updatedNotes:
            UpdatedNotesIsland(updater: updater, relaunchedBehind: relaunchedBehind, openOtherBuilds: openOtherBuilds)
        case .ready:
            UpdateReadyHighlightsIsland(updater: updater)
        }
    }
}
