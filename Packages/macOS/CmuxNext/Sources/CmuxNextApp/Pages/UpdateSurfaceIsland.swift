import CmuxNextSidebar
import CmuxNextUpdatedCard
import CmuxNextUpdater

/// The sidebar's native update surfaces: the staged update's highlights popover (`.ready`), the
/// "Updated to Nightly" card (`.updated`), and its hover notes popover (`.updatedNotes`). All three
/// are drawn natively in AppKit (`CmuxNextUpdatedCard`), with zero web views.
@MainActor
final class UpdateSurfaceIslands: SidebarUpdateSurfaces {
    private weak var services: AppServices?

    init(services: AppServices) { self.services = services }

    func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
        NativeUpdatedCard.island(
            kind,
            updater: services?.updater,
            relaunchedBehind: { [weak services] in services?.environment.relaunchBehind != nil },
            openOtherBuilds: { [weak services] in _ = services?.registry.perform("updates.channels") }
        )
    }
}
