// The paths, defaults, ranges and the choice enums (UpdatesChannelSetting, UpdatesMeteredSetting, UpdatesNotifySetting,
// UpdatesWebSetting)
// are generated from schemas/settings/source/updates.json (Schema/SettingsSchema+Updates*.generated.swift,
// cx-d5b5d); this file only parses.

/// `updates.*` in cmux.json (R114): automatic checks, downloads and
/// install on quit are on by default; every step can be turned off.
public nonisolated struct UpdatesSettings: Sendable, Equatable {
    /// The release ring this Mac follows in the cmux NEXT appcast (release rings).
    public var channel = UpdatesSettings.channelDefault
    public var checkAutomatically = UpdatesSettings.checkAutomaticallyDefault
    /// Seconds between automatic checks.
    public var checkIntervalSeconds = UpdatesSettings.checkIntervalDefault
    public var downloadAutomatically = UpdatesSettings.downloadAutomaticallyDefault
    /// One click on a found update's Update downloads, installs and restarts (off: the Update Ready card asks first).
    public var oneClickInstall = UpdatesSettings.oneClickInstallDefault
    /// What's New's Versions list offers Install on each build (off until a nightly proves it).
    public var whatsNewInstall = UpdatesSettings.whatsNewInstallDefault
    public var installOnQuit = UpdatesSettings.installOnQuitDefault
    /// A downloaded update installs by itself once the person is away (`installWhenIdleMinutes` with no
    /// input, or the screen locked), never over an unsent message; on by default in NIGHTLY (a build default).
    public var installWhenIdle = UpdatesSettings.installWhenIdleDefault
    /// Minutes cmux must be idle before `installWhenIdle` installs.
    public var installWhenIdleMinutes = UpdatesSettings.installWhenIdleMinutesDefault
    /// A relaunch keeps a picture of each window on screen until the new process drew (the relaunch
    /// afterimage). Off: the windows leave, and the relaunched app opens them again.
    public var keepWindowsDuringRestart = UpdatesSettings.keepWindowsDuringRestartDefault
    public var notify = UpdatesSettings.notifyDefault
    /// Previous builds kept for rollback (`cmux update rollback`).
    public var keepPreviousVersions = Int(UpdatesSettings.keepPreviousVersionsDefault)
    public var meteredNetwork = UpdatesSettings.meteredNetworkDefault
    /// Web UI updates between app updates (plans/cmux-next/web-ota.md); NIGHTLY builds only.
    public var web = UpdatesSettings.webDefault
    /// Pages and agent panes load from the server or overlay `~/.config/cmux/web-dev.json` names
    /// (the live web loop, docs/cmux-next/hot-reload.md); every build, on by default.
    public var liveWebReload = UpdatesSettings.liveWebReloadDefault
    /// The bottom-left "cmux Updated!" card after an update
    /// (WHATS-NEW-AFTER-UPDATE W1); managed config can force it off.
    public var showWhatsNew = UpdatesSettings.showWhatsNewDefault
    /// Seconds a nightly's idle install waits for agents, commands and input before it installs anyway.
    public var idleInstallMaxWaitSeconds = UpdatesSettings.idleInstallMaxWaitDefault
    /// Seconds keyboard and pointer input must be quiet before a nightly installs by itself.
    public var idleInstallQuietSeconds = UpdatesSettings.idleInstallQuietDefault

    public init() {}

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["updates"], diagnostics: &diagnostics) else { return settings }
        if let value = reader.choice("channel", UpdatesChannelSetting.self) { settings.channel = value }
        if let value = reader.bool("checkAutomatically") { settings.checkAutomatically = value }
        if let value = reader.number("checkIntervalSeconds", range: checkIntervalRange) { settings.checkIntervalSeconds = value }
        if let value = reader.bool("downloadAutomatically") { settings.downloadAutomatically = value }
        if let value = reader.bool("oneClickInstall") { settings.oneClickInstall = value }
        if let value = reader.bool("whatsNewInstall") { settings.whatsNewInstall = value }
        if let value = reader.bool("installOnQuit") { settings.installOnQuit = value }
        if let value = reader.bool("installWhenIdle") { settings.installWhenIdle = value }
        if let value = reader.number("installWhenIdleMinutes", range: installWhenIdleMinutesRange) {
            settings.installWhenIdleMinutes = value
        }
        if let value = reader.bool("keepWindowsDuringRestart") { settings.keepWindowsDuringRestart = value }
        if let legacy = root.value(at: notifyPath)?.stringValue.flatMap({ UpdatesNotifySetting.legacyValues[$0] }) {
            settings.notify = legacy
        } else if let value = reader.choice("notify", UpdatesNotifySetting.self) {
            settings.notify = value
        }
        if let value = reader.choice("meteredNetwork", UpdatesMeteredSetting.self) { settings.meteredNetwork = value }
        if let value = reader.choice("web", UpdatesWebSetting.self) { settings.web = value }
        if let value = reader.bool("liveWebReload") { settings.liveWebReload = value }
        if let value = reader.number("keepPreviousVersions", range: keepPreviousVersionsRange) { settings.keepPreviousVersions = Int(value) }
        if let value = reader.bool("showWhatsNew") { settings.showWhatsNew = value }
        if let value = reader.number("idleInstallMaxWaitSeconds", range: idleInstallMaxWaitRange) { settings.idleInstallMaxWaitSeconds = value }
        if let value = reader.number("idleInstallQuietSeconds", range: idleInstallQuietRange) { settings.idleInstallQuietSeconds = value }
        diagnostics = reader.diagnostics
        return settings
    }
}

