import Foundation

enum T3SharedContainer {
    static var appGroupID: String {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "CmuxMobileAppGroup") as? String,
           !configured.isEmpty {
            return configured
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.cmux.mobile"
        return "group.\(bundleID)"
    }

    static let urlScheme = "cmux"

    static var rootURL: URL? {
        guard let configured = Bundle.main.object(forInfoDictionaryKey: "CmuxMobileAppGroup") as? String,
              !configured.isEmpty else {
            return nil
        }
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: configured
        )
    }
}
