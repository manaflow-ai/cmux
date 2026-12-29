public import Foundation

/// Read-only projection of `updates.*` settings needed by `CmuxNextWebUpdates` without
/// depending on `CmuxNextSettings`.
public nonisolated protocol WebUpdatesSettingsProviding: Sendable {
    var channelRawValue: String { get }
    var checkAutomatically: Bool { get }
    var downloadAutomatically: Bool { get }
    var installWhenIdle: Bool { get }
    var checkIntervalSeconds: Double { get }
    var oneClickInstall: Bool { get }
    var whatsNewInstall: Bool { get }
    var installOnQuit: Bool { get }
    var installWhenIdleMinutes: Double { get }
    var notifyRawValue: String { get }
    var keepPreviousVersions: Int { get }
    var meteredNetworkRawValue: String { get }
    var webCas: Bool { get }
    var webInEffectRawValue: String { get }
    var liveWebReload: Bool { get }
    var idleInstallMaxWaitSeconds: Double { get }
    var idleInstallQuietSeconds: Double { get }
}
