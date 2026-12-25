import CmuxTelemetryUplink
import Foundation

/// How diagnostics sharing is decided on this build, for Settings' Share diagnostics switch and setup's diagnostics
/// page (docs/OBSERVABILITY.md, "Who sends"). Every build and every account has the switch, and a stored choice
/// decides wherever it is made; the mode is only what this build does before the person chooses.
public enum DiagnosticsSharingMode: Equatable, Sendable {
    /// Shares until the person turns it off: the cmux team's accounts on the App Store build, and cmux INTERNAL.
    case onByDefault
    /// Shares only once the person turns it on: every other account and build (developer builds included).
    case offByDefault

    /// The build's default. `bundleID` is the app's; `isTeam` whether the signed-in account is the cmux team's.
    public static func rule(bundleID: String?, isTeam: Bool) -> DiagnosticsSharingMode {
        switch bundleID {
        case "com.cmux.app": isTeam || TelemetryPreference.appStoreDefaultOn ? .onByDefault : .offByDefault
        case "dev.cmux.app.internal": .onByDefault
        default: .offByDefault
        }
    }

    /// This process's default.
    public static func current(isTeam: Bool, bundleID: String? = Bundle.main.bundleIdentifier) -> DiagnosticsSharingMode {
        rule(bundleID: bundleID, isTeam: isTeam)
    }

    /// Whether this build shares now: the stored choice, else the build's default.
    public static func shares(isTeam: Bool, storedChoice: Bool?, bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        storedChoice ?? (rule(bundleID: bundleID, isTeam: isTeam) == .onByDefault)
    }

    /// Whether setup offers its diagnostics page: on every build and to every account, cmux team included, while no
    /// choice is stored. A choice made before (on this install, by an earlier version, or under another account on
    /// this phone) is never asked about again.
    public static func offersOnboardingChoice(storedChoice: Bool?) -> Bool {
        storedChoice == nil
    }

    /// ``offersOnboardingChoice(storedChoice:)`` for this process, reading the stored choice now. A simulator asks
    /// only when launched with `CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE=1`: simulators run the UI suites, and every other
    /// suite's setup walk would meet a page it does not expect.
    public static func offersOnboardingChoice(defaults: UserDefaults = .standard,
                                              environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        #if targetEnvironment(simulator)
        guard environment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] == "1" else { return false }
        #endif
        return offersOnboardingChoice(storedChoice: TelemetryPreference.userChoice(defaults))
    }
}

#if DEBUG
extension DiagnosticsSharingMode {
    /// DEBUG launches only (`-cmux-mobile-fresh-diagnostics-choice`): forgets the stored choice, so a UI test starts as a
    /// phone that never answered.
    public static func forgetChoiceForTesting(defaults: UserDefaults = .standard) {
        TelemetryPreference.setUserChoice(nil, defaults: defaults)
    }
}
#endif
