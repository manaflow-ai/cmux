public import CmuxNextBrowser
public import CmuxNextSettings

extension BrowserLinkClickMapping {
    /// Pure: cmux.json `browser.links.*` as the browser module's value (1:1).
    public init(_ setting: BrowserLinkClickSetting) {
        func action(_ value: BrowserLinkClickSetting.Action) -> BrowserLinkAction {
            switch value {
            case .currentTab: .currentTab
            case .backgroundTab: .backgroundTab
            case .foregroundTab: .foregroundTab
            case .linkPlacement: .linkPlacement
            case .newWindow: .newWindow
            case .download: .download
            }
        }
        self.init(cmdClick: action(setting.cmdClick), cmdShiftClick: action(setting.cmdShiftClick), shiftClick: action(setting.shiftClick),
                  optionClick: action(setting.optionClick), middleClick: action(setting.middleClick))
    }
}

/// Both engines follow every loaded snapshot's `browser.links.*`, managed
/// Chrome policies, and browser security preferences (`browser.safeBrowsing`,
/// `browser.httpsFirst`).
@MainActor
public struct BrowserLinkClickPreference {
    public init() {}
    /// Retains the app-lifetime preference observers; returns the owner token
    /// if a caller/test wants to scope their lifetime.
    @discardableResult
    public static func follow(_ settings: SettingsController, webKit: WebKitEngine, cef: CEFEngine) -> AnyObject {
        let loops = BrowserPreferenceLoops()
        cef.builtInAdBlocker = { [weak settings] in settings?.snapshot.browserBuiltInAdBlocker ?? true }  // browser.builtInAdBlocker, read at Chromium start
        // Chrome enterprise policies and browser security follow from here too: AppDelegate is at its line budget.
        BrowserManagedPolicyPreference.follow(settings, webKit: webKit, cef: cef, loops: loops)
        BrowserSecurityPreference.follow(settings, webKit: webKit, cef: cef, loops: loops)
        var last: BrowserLinkClickSetting?
        loops.add(ObservationLoop { [weak settings, weak webKit, weak cef] in
            guard let setting = settings?.snapshot.browserLinkClicks, setting != last else { return }
            last = setting
            let mapping = BrowserLinkClickMapping(setting)
            webKit?.linkClicks = mapping
            cef?.linkClicks = mapping
        })
        webKit.preferenceObservers.append(loops)
        return loops
    }
}
