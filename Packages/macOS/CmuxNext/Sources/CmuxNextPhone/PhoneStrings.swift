import Foundation

/// The phone tab's user-facing strings (Localizable.xcstrings in this module).
struct PhoneStrings {
    static var noPhones: String {
        t("phone.noPhones", "No phones. Add an iOS simulator in Xcode or an Android emulator in Android Studio.")
    }
    /// The picker's section headers: real phones, then simulators and emulators.
    static var realPhones: String { t("phone.picker.devices", "Devices") }
    static var simulators: String { t("phone.picker.simulators", "Simulators") }
    static var boot: String { t("phone.boot", "Boot") }
    static var booting: String { t("phone.booting", "Booting…") }
    static var home: String { t("phone.home", "Home") }
    static var lock: String { t("phone.lock", "Lock") }
    static var appSwitcher: String { t("phone.appSwitcher", "App Switcher") }
    static var screenshot: String { t("phone.screenshot", "Screenshot") }
    static var record: String { t("phone.record", "Record") }
    static var stop: String { t("phone.stop", "Stop") }
    static var sendToChief: String { t("phone.sendToChief", "Send to Chief") }
    static var sent: String { t("phone.sent", "Sent to Chief.") }
    static var notesPlaceholder: String { t("phone.notes", "What went wrong?") }
    static var screenLabel: String { t("phone.screenLabel", "Phone screen") }
    static var recordingHint: String { t("phone.recordingHint", "Recording the screen, your inputs and the device log.") }
    static var shutDownHint: String { t("phone.shutDownHint", "This phone is shut down. Boot it to see its screen.") }
    static var stillFrameHint: String { t("phone.stillFrame", "The screen updates after each action.") }
    /// Every status line that describes a state rather than a result, so a stale one can be cleared.
    static var hints: Set<String> { [recordingHint, shutDownHint, stillFrameHint, booting] }

    // Failures, one short sentence each (PhoneErrorCopy).
    static var errorUnlockForScreenshot: String {
        t("phone.error.unlockForScreenshot", "Unlock the iPhone and keep it connected to take a screenshot.")
    }
    static var errorUnlock: String { t("phone.error.unlock", "Unlock the iPhone and keep it connected, then try again.") }
    static var errorScreenshot: String { t("phone.error.screenshot", "Couldn’t take a screenshot of the iPhone.") }
    static var errorReachPhone: String { t("phone.error.reachPhone", "Couldn’t reach the iPhone. Check that it’s connected.") }
    static var errorSimulator: String { t("phone.error.simulator", "The simulator didn’t respond. Try again.") }
    static var errorGone: String { t("phone.error.gone", "This phone isn’t available anymore.") }
    static var errorBootFirst: String { t("phone.error.bootFirst", "Boot this phone first.") }
    static var errorUnsupported: String { t("phone.error.unsupported", "This phone can’t do that yet.") }
    static var errorNoXcode: String { t("phone.error.noXcode", "Install Xcode to use iOS simulators.") }
    static var errorNoAndroidSDK: String { t("phone.error.noAndroidSDK", "Install Android Studio to use Android emulators.") }
    static var errorOutsideScreen: String { t("phone.error.outsideScreen", "That point is outside the phone’s screen.") }
    static var errorDriverSetup: String { t("phone.error.driverSetup", "Set up iPhone control in Settings to use this iPhone.") }
    static var errorAgentRefused: String { t("phone.error.agentRefused", "An agent’s action on this phone was stopped.") }
    static var errorGeneric: String { t("phone.error.generic", "Something went wrong with the phone. Try again.") }

    // iPhone Use: an agent drives the phone.
    static func agentUsing(_ agent: String?) -> String {
        guard let agent else { return t("phone.iphoneUse.agentUsing", "An agent is using this iPhone") }
        return String(format: t("phone.iphoneUse.namedAgentUsing", "%@ is using this iPhone"), agent)
    }
    static var agentsStopped: String { t("phone.iphoneUse.stopped", "Agents are stopped on this iPhone") }
    static var stopAgent: String { t("phone.iphoneUse.stop", "Stop") }
    static var allowAgain: String { t("phone.iphoneUse.allowAgain", "Allow Again") }

    static func saved(_ path: String) -> String {
        String(format: t("phone.saved", "Saved to %@"), path)
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
