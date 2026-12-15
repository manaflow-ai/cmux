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
        set(enabled, defaults: .standard, status: { SMAppService.mainApp.status }) {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        }
    }

    static func set(_ enabled: Bool, defaults: UserDefaults, status: () -> SMAppService.Status,
                    update: () throws -> Void) {
        do {
            try update()
        } catch {
            // ServiceManagement throws even for an already registered or already removed item.
            // Only recheck on error, and keep ownership for a failed removal that still needs a retry.
            guard defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey) else { return }
            let current = status()
            guard enabled ? (current == .enabled || current == .requiresApproval) : current == .notRegistered else { return }
        }
        // An explicit choice here supersedes any registration made by Stay Ready.
        defaults.removeObject(forKey: BackgroundReadySetting.ownsLoginItemKey)
    }
}
