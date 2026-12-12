import Foundation

/// Strings of the any-content pane (Resources/Localizable.xcstrings).
nonisolated enum RemoteLayerStrings {
    private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    static var forcedToQuit: String { t("remoteLayer.forcedToQuit", "forced to quit") }
    static var tabTitle: String { t("remoteLayer.tab.title", "Helper") }
    static var emptyTitle: String { t("remoteLayer.empty.title", "No helper") }
    static var emptyDetail: String { t("remoteLayer.empty.detail", "Choose a helper app to show its window in this pane.") }
    static var chooseHelper: String { t("remoteLayer.empty.choose", "Choose Helper…") }
    static var chooseMessage: String { t("remoteLayer.choose.message", "Choose a helper app built with the cmux pane SDK.") }
    static var pausedDetail: String { t("remoteLayer.paused.detail", "This helper was open before cmux restarted.") }
    static func start(_ name: String) -> String { String(format: t("remoteLayer.paused.start", "Start %@"), name) }
    static func starting(_ name: String) -> String { String(format: t("remoteLayer.starting", "Starting %@…"), name) }
    static func notResponding(_ name: String) -> String { String(format: t("remoteLayer.hang.title", "%@ is not responding"), name) }
    static var notRespondingDetail: String {
        t("remoteLayer.hang.detail", "It runs in its own process, so cmux keeps working. Wait for it, or force it to quit.")
    }
    static var forceQuit: String { t("remoteLayer.hang.forceQuit", "Force Quit") }
    static func crashed(_ name: String) -> String { String(format: t("remoteLayer.crash.title", "%@ quit unexpectedly"), name) }
    static func crashedDetail(_ reason: String) -> String {
        String(format: t("remoteLayer.crash.detail", "The helper ended (%@). cmux and your other panes are unaffected."), reason)
    }
    static func quit(_ name: String) -> String { String(format: t("remoteLayer.quit.title", "%@ quit"), name) }
    static var quitDetail: String { t("remoteLayer.quit.detail", "The helper closed its window.") }
    static var reopen: String { t("remoteLayer.reopen", "Reopen") }
}
