public import CmuxNextBrowser
public import CmuxNextSettings

extension BrowserHTTPSFirstMode {
    public nonisolated init(_ setting: BrowserHTTPSFirstSetting) {
        switch setting {
        case .off: self = .off
        case .balanced: self = .balanced
        case .strict: self = .strict
        }
    }
}

/// Retains app-lifetime `ObservationLoop` handles for browser preference
/// followers without a raw `withObservationTracking` or `Task { @MainActor }`.
@MainActor
final class BrowserPreferenceLoops {
    private var loops: [ObservationLoop] = []

    func add(_ loop: ObservationLoop) {
        loops.append(loop)
    }
}

/// Connects `browser.safeBrowsing` and `browser.httpsFirst` from `SettingsController`
/// to both browser engines and constructs the process's `SafeBrowsingService`
/// without static singletons (CMUX-2524, CMUX-2526, CMUX-2530).
@MainActor
public struct BrowserSecurityPreference {
    public init() {}
    static func follow(_ settings: SettingsController, webKit: WebKitEngine, cef: CEFEngine, loops: BrowserPreferenceLoops) {
        let backend = SafeBrowsingConfiguration.resolve().map { SafeBrowsingHTTPBackend(configuration: $0) }
        let safeBrowsing = SafeBrowsingService(backend: backend)
        let initial = settings.snapshot.browserSecurity
        safeBrowsing.isEnabled = initial.safeBrowsing
        let initialMode = BrowserHTTPSFirstMode(initial.httpsFirst)
        webKit.configureSafeBrowsing(safeBrowsing)
        webKit.setHTTPSFirst(initialMode)
        CEFSecurity.configureSafeBrowsing(safeBrowsing)
        CEFSecurity.setHTTPSFirst(initialMode)
        var last = initial
        loops.add(ObservationLoop { [weak settings, weak webKit] in
            guard let security = settings?.snapshot.browserSecurity, security != last else { return }
            last = security
            let mode = BrowserHTTPSFirstMode(security.httpsFirst)
            safeBrowsing.isEnabled = security.safeBrowsing
            webKit?.setHTTPSFirst(mode)
            webKit?.syncSafeBrowsing()
            CEFSecurity.setHTTPSFirst(mode)
            CEFSecurity.syncSafeBrowsing()
        })
    }
}
