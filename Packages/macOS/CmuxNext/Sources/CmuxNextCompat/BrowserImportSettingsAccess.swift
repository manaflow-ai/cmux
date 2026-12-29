/// Narrow browser-import settings access so `CmuxNextImportCards` does not depend on `CmuxNextSettings`.
@MainActor
public protocol BrowserImportSettingsAccess: AnyObject, Sendable {
    var browserImportEnabled: Bool { get }
    var browserImportCookieSync: Bool { get }
    var browserImportCookieBanner: Bool { get }
    func setBrowserImportCookieBanner(_ shown: Bool) async throws
}

/// Narrow config snapshot view for `BrowserImportGate.prime(_:)`.
public nonisolated protocol BrowserImportConfigSnapshot {
    var browserImportEnabled: Bool { get }
}
