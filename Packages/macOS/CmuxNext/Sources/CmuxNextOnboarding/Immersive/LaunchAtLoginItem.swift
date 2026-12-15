import CmuxNextSettings
import Foundation
import ServiceManagement

/// The app's login item, for the walk's "open at login" row.
@MainActor
enum LaunchAtLoginItem {
    /// Reads the item's status off the main thread, then hands it to `apply`. The read is a system service
    /// call that can take more than half a second on a first launch; its row shows several steps after Splash.
    static func readOffMain(_ apply: @escaping @MainActor (Bool) -> Void) {
        // task-owner: one background read of the login item status; ends with the read.
        Task {
            let enabled = await Task.detached(priority: .utility) { SMAppService.mainApp.status == .enabled }.value
            apply(enabled)
        }
    }

    static func set(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            // An explicit choice here supersedes any registration made by Stay Ready.
            UserDefaults.standard.removeObject(forKey: BackgroundReadySetting.ownsLoginItemKey)
        } catch {
            // Unsigned dev builds may refuse SMAppService registration; the walk still reflects the toggle.
        }
    }
}
