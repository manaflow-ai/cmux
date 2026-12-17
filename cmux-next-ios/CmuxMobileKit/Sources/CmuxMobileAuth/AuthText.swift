import Foundation

/// The sign-in, team and account-deletion messages the auth model hands to the screens, from
/// this module's catalog (the app's main bundle has none). Static keys with the English text as
/// the default, so a Linux build, which compiles no catalog, still reads English.
// lint:allow namespace-type -- string table
enum AuthText {
    /// This module's catalog, for tests that read one language.
    static var bundle: Bundle { .module }
    static var notSignedIn: String { String(localized: "mobile.auth.notSignedIn", defaultValue: "Not signed in.", bundle: .module) }
    static var deleteServiceData: String { String(localized: "mobile.auth.delete.serviceData", defaultValue: "Couldn't remove your devices from the cmux service. Check your connection and try again.", bundle: .module) }
    static var deleteOffline: String { String(localized: "mobile.auth.delete.offline", defaultValue: "You're offline. Connect to the internet and try again.", bundle: .module) }
    static var deleteUnconfirmed: String { String(localized: "mobile.auth.delete.unconfirmed", defaultValue: "Couldn't confirm the account was deleted. Try again in a moment.", bundle: .module) }
    static var deleteFailedContact: String { String(localized: "mobile.auth.delete.failedContact", defaultValue: "Your account couldn't be deleted. Try again, or contact support from cmux.com.", bundle: .module) }
    static var deleteFailed: String { String(localized: "mobile.auth.delete.failed", defaultValue: "Your account couldn't be deleted. Try again.", bundle: .module) }
    static var signInOffline: String { String(localized: "mobile.auth.signIn.offline", defaultValue: "You're offline. Check your connection and try again.", bundle: .module) }
    static var signInUnreachable: String { String(localized: "mobile.auth.signIn.unreachable", defaultValue: "Couldn't reach the sign-in service. Check your connection and try again.", bundle: .module) }
    static var signInTimedOut: String { String(localized: "mobile.auth.signIn.timedOut", defaultValue: "Sign-in timed out. Check your connection and try again.", bundle: .module) }
    static func signInFailed(_ provider: String) -> String {
        String(localized: "mobile.auth.signIn.failed", defaultValue: "Couldn't sign in with \(provider). Try again.", bundle: .module)
    }
    static var teamsUnavailable: String { String(localized: "mobile.auth.teams.unavailable", defaultValue: "Your account can't create teams.", bundle: .module) }
    static var teamsInvalidName: String { String(localized: "mobile.auth.teams.invalidName", defaultValue: "Team names are 1 to 120 characters.", bundle: .module) }
    static var teamsLoadFailed: String { String(localized: "mobile.auth.teams.loadFailed", defaultValue: "Couldn't load your teams.", bundle: .module) }
    static var somethingWentWrong: String { String(localized: "mobile.auth.generic", defaultValue: "Something went wrong. Try again.", bundle: .module) }
}
