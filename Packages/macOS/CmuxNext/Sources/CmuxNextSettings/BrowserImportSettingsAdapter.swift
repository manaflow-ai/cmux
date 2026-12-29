public import CmuxNextCompat

/// Narrow adapter bridging `SettingsController` to `BrowserImportSettingsAccess` without growing `SettingsController`.
@MainActor
public final class BrowserImportSettingsAdapter: BrowserImportSettingsAccess {
    private let settings: SettingsController

    public init(_ settings: SettingsController) {
        self.settings = settings
    }

    public var browserImportEnabled: Bool { settings.snapshot.browserImportEnabled }
    public var browserImportCookieSync: Bool { settings.snapshot.browserImportCookieSync }
    public var browserImportCookieBanner: Bool { settings.snapshot.browserImportCookieBanner }

    public func setBrowserImportCookieBanner(_ shown: Bool) async throws {
        try await settings.setSetting(at: BrowserCookieBannerSetting.configPath, to: .bool(shown), by: SettingWriter.currentRun())
    }
}
