#if os(iOS)
import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
import Foundation

/// Whether setup asks the Share diagnostics question (`SetupFlow.Step.diagnostics`).
///
/// Only a person who has the Share diagnostics switch and has never used it is asked: an App Store build
/// (`com.cmux.app`), an account that is not the cmux team's, and no stored choice. cmux team accounts and
/// cmux INTERNAL always share and are never asked; a development build sends nothing and has no question.
/// A stored choice, either way, is kept: on a relaunch, after an update, and for the next account that signs
/// in on this iPhone. The rule is ``HelpPage/sharing(bundleID:audience:)``, the one the Settings row follows,
/// so the question appears exactly where the switch does.
public enum DiagnosticsOptInOffer {
    /// The rule. `bundleID` is the app's, `audience` the signed-in account's, `storedChoice` the saved
    /// answer (`TelemetryPreference.userChoice`), nil until the person makes one.
    public static func isDue(bundleID: String?, audience: ConnectivityAudience, storedChoice: Bool?) -> Bool {
        storedChoice == nil && HelpPage.sharing(bundleID: bundleID, audience: audience) == .choice
    }

    /// Whether this build asks the account with `email` now.
    public static func isDue(email: String?, defaults: UserDefaults = .standard) -> Bool {
        TelemetryPreference.userChoice(defaults) == nil && HelpPage.currentSharing(audience: ConnectivityAudience(email: email)) == .choice
    }

    #if DEBUG && targetEnvironment(simulator)
    /// UI tests start from "never chose": `CMUX_MOBILE_TEST_DIAGNOSTICS_FORGET=1` removes the stored choice at
    /// launch (a launch argument can set a default, never unset one). Simulator DEBUG builds only.
    public static func forgetChoiceForTests(environment: [String: String] = ProcessInfo.processInfo.environment,
                                            defaults: UserDefaults = .standard) {
        guard environment["CMUX_MOBILE_TEST_DIAGNOSTICS_FORGET"] == "1" else { return }
        TelemetryPreference.setUserChoice(nil, defaults: defaults)
    }
    #endif
}
#endif
