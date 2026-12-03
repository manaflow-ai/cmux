public import Foundation

/// A Cloud chat's file and secret ask cards' text (the App's `CloudAccessAsks`). Keys live in Resources/Cloud.xcstrings.
public struct CloudAccessStrings {
    public init() {}
    public static func ask(_ machine: String, _ path: String) -> String {
        String(format: String(localized: "cloud.access.ask", defaultValue: "An agent on %1$@ asks for %2$@ from this Mac.", table: "Cloud", bundle: .localizedModule),
               machine, path)
    }
    public static func unshareable(_ machine: String, _ path: String) -> String {
        String(format: String(localized: "cloud.access.unshareable", defaultValue: "An agent on %1$@ asks for %2$@, which can't be shared from this Mac.",
                              table: "Cloud", bundle: .localizedModule), machine, path)
    }
    public static func leadsTo(_ target: String) -> String {
        String(format: String(localized: "cloud.access.leadsTo", defaultValue: "It leads to %@.", table: "Cloud", bundle: .localizedModule), target)
    }
    public static func reason(_ reason: String) -> String {
        String(format: String(localized: "cloud.access.reason", defaultValue: "The agent says: %@", table: "Cloud", bundle: .localizedModule), reason)
    }
    public static var allowOnce: String { String(localized: "cloud.access.allowOnce", defaultValue: "Allow once", table: "Cloud", bundle: .localizedModule) }
    public static func always(_ folder: String) -> String {
        String(format: String(localized: "cloud.access.always", defaultValue: "Always for %@", table: "Cloud", bundle: .localizedModule), folder)
    }
    public static func alwaysHint(_ folder: String) -> String {
        String(format: String(localized: "cloud.access.alwaysHint", defaultValue: "Share %@ with this chat, read-only, until it comes back", table: "Cloud",
                              bundle: .localizedModule), folder)
    }
    public static func alwaysShares(_ folder: String) -> String {
        String(format: String(localized: "cloud.access.alwaysShares", defaultValue: "Always shares %@ read-only.", table: "Cloud", bundle: .localizedModule), folder)
    }
    public static func grantRefused(_ path: String) -> String {
        String(format: String(localized: "cloud.access.grantRefused", defaultValue: "This Mac can't share %@.", table: "Cloud", bundle: .localizedModule), path)
    }
    public static func answerFailed(_ path: String) -> String {
        String(format: String(localized: "cloud.access.answerFailed", defaultValue: "Couldn't answer the request for %@.", table: "Cloud", bundle: .localizedModule), path)
    }
    public static func secretAsk(_ machine: String, _ name: String) -> String {
        String(format: String(localized: "cloud.access.secretAsk", defaultValue: "An agent on %1$@ asks you for the secret %2$@. What you enter goes to this one request only.",
                              table: "Cloud", bundle: .localizedModule), machine, name)
    }
    public static var secretPlaceholder: String {
        String(localized: "cloud.access.secretPlaceholder", defaultValue: "Type or paste the secret", table: "Cloud", bundle: .localizedModule)
    }
    public static var shareOnce: String { String(localized: "cloud.access.shareOnce", defaultValue: "Share once", table: "Cloud", bundle: .localizedModule) }
    public static var deny: String { String(localized: "cloud.access.deny", defaultValue: "Deny", table: "Cloud", bundle: .localizedModule) }
}
