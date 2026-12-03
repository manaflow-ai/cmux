public import CmuxNextSidebar
public import CmuxNextUpdater
import CmuxNextDesign

/// Picks the native Updated card and its changes popover over the changelog page's (Debug Settings
/// `sidebar.updatedCard.native`, ``ThemeDecorations/nativeUpdatedCard``, on by default; off draws the page's card).
public struct NativeUpdatedCard {
    public init() {}
    /// The native island for `kind`; nil for the staged update's highlights (`ready`) or while the setting is off.
    /// - Parameters:
    ///   - relaunchedBehind: cmux relaunched behind another app after an automatic install.
    ///   - openOtherBuilds: opens the channels page (the popover's Other builds).
    @MainActor
    public static func island(_ kind: SidebarUpdateSurfaceKind, updater: UpdaterService?, relaunchedBehind: @escaping @MainActor () -> Bool,
                              openOtherBuilds: @escaping @MainActor () -> Void) -> (any SidebarSurfaceIsland)? {
        guard kind.showsLastUpdate, ThemeDecorations.nativeUpdatedCard.value else { return nil }
        guard kind == .updatedNotes else { return UpdatedCardIsland(updater: updater, relaunchedBehind: relaunchedBehind) }
        return UpdatedNotesIsland(updater: updater, relaunchedBehind: relaunchedBehind, openOtherBuilds: openOtherBuilds)
    }
}
