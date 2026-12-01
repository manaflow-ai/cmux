import AppKit
import CmuxNextCompat
import CmuxNextSettings
import CmuxNextUpdater
import Observation

/// Hands managed device keys from the managed policy (the settings
/// controller is the one reader) to their owners: `UpdateChannel` and
/// `MinimumVersion` to the updater (P17-2).
@MainActor
struct ManagedPolicyBridge {
    let settings: SettingsController
    let updater: UpdaterService

    func start() {
        let settings = settings
        apply(settings.forcedManagedValuesNow())
        // task-owner: app-lifetime observation of the managed policy; ends with the process
        Task { [weak updater] in
            for await policy in ObservationStream({ settings.managedPolicy }) {
                guard updater != nil else { return }
                apply(policy)
            }
        }
        // A required update dismissed with Escape comes back when the app is next activated.
        // task-owner: app-lifetime activation observer; ends with the process
        Task { [weak updater] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                updater?.recheckRequiredUpdate()
            }
        }
    }

    private func apply(_ policy: [String: JSONValue]) {
        updater.applyManagedPolicy(channel: policy["UpdateChannel"]?.stringValue,
                                   minimumVersion: policy["MinimumVersion"]?.stringValue)
    }
}
