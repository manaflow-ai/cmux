public import Foundation

/// One provider per install: a random id kept in the app's defaults (moved from the App's `AppBrowserHost`).
public nonisolated struct ProviderInstallID {
    public nonisolated init() {}
    public static func read(defaults: UserDefaults = .standard) -> String {
        let key = "cmux.next.browserHost.installID"
        if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
        let id = "inst_" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: key)
        return id
    }
}
