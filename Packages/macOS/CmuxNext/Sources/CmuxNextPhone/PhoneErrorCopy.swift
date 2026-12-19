import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.error")

/// What a person sees when a phone call fails: one short sentence in the app's language that says what to do.
/// The full ``PhoneError/description`` (a tool's stderr, CoreDevice's error dictionaries) stays in the log and
/// in what agents and the CLI get; the phone tab never shows it (Aziz, 2026-12-10: a devicectl dump filled the tab).
enum PhoneErrorCopy {
    /// The sentence for `error`; logs the full detail.
    static func forPerson(_ error: any Error) -> String {
        let detail = (error as? PhoneError)?.description ?? String(describing: error)
        logger.error("phone: \(detail, privacy: .public)")
        return sentence(error)
    }

    static func sentence(_ error: any Error) -> String {
        guard let error = error as? PhoneError else { return PhoneStrings.errorGeneric }
        switch error {
        case .commandFailed(let command, _, let stderr):
            let devicectl = command.hasPrefix("devicectl")
            let screenshot = command.contains("screenshot")
            if devicectl, needsUnlock(stderr) {
                return screenshot ? PhoneStrings.errorUnlockForScreenshot : PhoneStrings.errorUnlock
            }
            if devicectl { return screenshot ? PhoneStrings.errorScreenshot : PhoneStrings.errorReachPhone }
            return command.hasPrefix("simctl") ? PhoneStrings.errorSimulator : PhoneStrings.errorGeneric
        case .unknownDevice: return PhoneStrings.errorGone
        case .notRunning: return PhoneStrings.errorBootFirst
        case .unsupported, .untypable: return PhoneStrings.errorUnsupported
        case .missingTool(.xcode): return PhoneStrings.errorNoXcode
        case .missingTool(.androidSDK): return PhoneStrings.errorNoAndroidSDK
        case .outsideScreen: return PhoneStrings.errorOutsideScreen
        case .driverNotReady(_, .needsSetup), .driverNotReady(_, .ready): return PhoneStrings.errorDriverSetup
        case .driverNotReady(_, .unavailable): return PhoneStrings.errorUnsupported
        case .iPhoneUseDenied, .stoppedByPerson: return PhoneStrings.errorAgentRefused
        case .timedOut: return PhoneStrings.errorReachPhone
        case .mirroringPaused: return MirroringStrings.lockPhone
        case .notRecording, .alreadyRecording, .unreadable: return PhoneStrings.errorGeneric
        }
    }

    /// Whether devicectl's stderr says the phone must be unlocked, trusted or kept awake: CoreDevice's 4016 (the
    /// device cannot meet the usage assertion it needs, a locked or sleeping phone), a locked or untrusted phone.
    static func needsUnlock(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return ["coredeviceerror error 4016", "usage assertion", "device is locked", "passcode", "not trusted",
                "trust this computer", "pairing"].contains { text.contains($0) }
    }
}
