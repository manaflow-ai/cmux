public import CmuxNextPageContract
import CmuxNextWebUpdates
import CmuxNextWakeups
import Foundation

@MainActor
struct UpdaterSettingsBridge {
    let service: UpdaterService

    /// Applies `updates.*` from cmux.json (R114): the web updates, live web reload, the gate's
    /// preferences, and Sparkle's schedule and download behavior.
    func apply(_ updates: any WebUpdatesSettingsProviding) {
        WebUpdates.shared.follow(updates)
        WebUpdates.shared.hostBridge?.setDevOverrideAllowed(updates.liveWebReload)
        let preferences = UpdatePreferences(
            installOnQuit: updates.installOnQuit,
            notify: UpdateNotifyMode(rawValue: updates.notifyRawValue) ?? .badge,
            keepPreviousVersions: updates.keepPreviousVersions, oneClickInstall: updates.oneClickInstall, whatsNewInstall: updates.whatsNewInstall)
        if service.preferences != preferences { service.preferences = preferences }
        service.configure(checkAutomatically: updates.checkAutomatically, checkInterval: updates.checkIntervalSeconds,
                          downloadAutomatically: updates.downloadAutomatically,
                          metered: UpdateMeteredMode(rawValue: updates.meteredNetworkRawValue) ?? .deferLowData, ring: updates.channelRawValue, idleInstall: (updates.idleInstallMaxWaitSeconds, updates.idleInstallQuietSeconds),
                          installWhenIdleMinutes: updates.installWhenIdle ? updates.installWhenIdleMinutes : nil)
    }

    /// NIGHTLY's install check (``NightlyInstallCheck``): once per build, a canary chat to this
    /// build's acpmux daemon (`host`, the app's agent host); a refusal rolls app and daemon back to
    /// the last build that passed. `notify` posts the one line to the daemon's notification ledger,
    /// which outlives the relaunch.
    func attachInstallCheck(canary: @escaping @MainActor () async -> InstallCanaryResult?, notify: @escaping @MainActor (_ title: String, _ body: String) -> Void) {
        let check = NightlyInstallCheck(service)
        guard check.isEnabled else { return }
        let directories = service.pulledWatch.stateDirectories()
        // task-owner: one check per launch that ends by itself (each step has its own deadline); it starts
        // from this main-actor call at launch, at background priority, and does its waiting off the main actor.
        Task(priority: WorkPriority.bestEffort.taskPriority) {
            await check.run(canary: canary, stateDirectories: directories, notify: notify)
        }
    }

    func rollbackBuild(to build: String?, checkOnly: Bool, stateDirectories: [URL?]) async throws -> String {
        do {
            return try await UpdateDropBack(service).run(to: build, checkOnly: checkOnly, stateDirectories: stateDirectories).build
        } catch let refusal as RollbackRefusal {
            throw UpdateBuildRollbackRefusal(message: refusal.message)
        }
    }
}

extension UpdaterService {
    public func apply(_ updates: any WebUpdatesSettingsProviding) { UpdaterSettingsBridge(service: self).apply(updates) }
    public func attachInstallCheck(canary: @escaping @MainActor () async -> InstallCanaryResult?, notify: @escaping @MainActor (_ title: String, _ body: String) -> Void) { UpdaterSettingsBridge(service: self).attachInstallCheck(canary: canary, notify: notify) }
}
