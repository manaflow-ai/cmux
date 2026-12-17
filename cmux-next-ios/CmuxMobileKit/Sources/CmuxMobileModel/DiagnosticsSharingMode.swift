import CmuxTelemetryUplink
import Foundation

/// How diagnostics sharing is decided on this build, for Settings' Share diagnostics row and setup's
/// optional diagnostics page (docs/OBSERVABILITY.md, "Who sends").
public enum DiagnosticsSharingMode: Equatable, Sendable {
    /// The person's own switch: an App Store build signed in to an account that is not the cmux team's.
    case choice
    /// Always on: the cmux team's accounts and cmux INTERNAL. Never asked.
    case always
    /// This build sends nothing (Debug, Demo, simulator). Never asked.
    case none

    /// The build's rule. `bundleID` is the app's; `isTeam` whether the signed-in account is the cmux team's.
    public static func rule(bundleID: String?, isTeam: Bool) -> DiagnosticsSharingMode {
        switch bundleID {
        case "com.cmux.app": isTeam ? .always : .choice
        case "dev.cmux.app.internal": .always
        default: .none
        }
    }

    /// This process's rule. A DEBUG simulator build launched with `CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE=1` gets the
    /// App Store switch, so UI tests can exercise it without enabling uploads on a developer build.
    public static func current(isTeam: Bool, bundleID: String? = Bundle.main.bundleIdentifier,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> DiagnosticsSharingMode {
        #if DEBUG && targetEnvironment(simulator)
        if environment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] == "1" { return .choice }
        #endif
        return rule(bundleID: bundleID, isTeam: isTeam)
    }

    /// Whether setup offers its diagnostics page: only where the person has a switch, never to a cmux team account
    /// (whatever the build), and only while no choice is stored. A choice made before (on this install, by an earlier
    /// version, or under another account on this phone) is never asked about again.
    public static func offersOnboardingChoice(mode: DiagnosticsSharingMode, isTeam: Bool, storedChoice: Bool?) -> Bool {
        mode == .choice && !isTeam && storedChoice == nil
    }

    /// ``offersOnboardingChoice(mode:isTeam:storedChoice:)`` for this process, reading the stored choice now.
    public static func offersOnboardingChoice(isTeam: Bool, defaults: UserDefaults = .standard) -> Bool {
        offersOnboardingChoice(mode: current(isTeam: isTeam), isTeam: isTeam, storedChoice: TelemetryPreference.userChoice(defaults))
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
