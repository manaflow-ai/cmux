import Foundation

/// The Chrome policy enum values that cmux must apply to app-owned browser
/// surfaces as well as Chromium's native UI.
public struct ChromeBrowserPolicy {
    public init() {}
    public static func developerToolsDisabled(_ policy: [String: JSONValue]) -> Bool {
        // DeveloperToolsAvailability = 1 means disallowed. Unknown values are
        // ignored, matching Chrome's policy validation.
        policy["DeveloperToolsAvailability"]?.intValue == 1
    }

    public static func incognitoMode(_ policy: [String: JSONValue]) -> IncognitoMode {
        guard let value = policy["IncognitoModeAvailability"]?.intValue,
              let mode = IncognitoMode(rawValue: value) else { return .enabled }
        return mode
    }

    /// Chrome's DownloadRestrictions enum, retained for the browser engines
    /// that enforce downloads natively. Invalid values mean unrestricted.
    public static func downloadRestrictions(_ policy: [String: JSONValue]) -> DownloadRestrictions {
        guard let value = policy["DownloadRestrictions"]?.intValue,
              let restriction = DownloadRestrictions(rawValue: value) else { return .none }
        return restriction
    }

    public enum IncognitoMode: Int, Sendable, Equatable {
        case enabled = 0
        case disabled = 1
        case forced = 2
    }

    public enum DownloadRestrictions: Int, Sendable, Equatable {
        case none = 0
        case dangerous = 1
        case potentiallyDangerous = 2
        case all = 3
    }
}
