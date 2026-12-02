import Foundation

// A page's screen share in the Screen Sharing helper (`BrowserPromptKind.screenShareSources`, `.helperCaptureOff`;
// CEFPageCapture). `helper` is the helper's name as System Settings lists it ("cmux NIGHTLY Helper").
extension Strings {
    static func screenSharePick(_ origin: String) -> String {
        String(localized: "browser.screenShare.pick", defaultValue: "\(origin) wants to share your screen. Choose what to share.",
               bundle: .localizedModule)
    }

    static func screenShareHelperReady(_ helper: String) -> String {
        String(localized: "browser.screenShare.helperReady", defaultValue: "\(helper) can record the screen now.", bundle: .localizedModule)
    }

    static var screenShareShare: String {
        String(localized: "browser.screenShare.share", defaultValue: "Share", bundle: .localizedModule)
    }

    static var screenShareEntireScreen: String {
        String(localized: "browser.screenShare.entireScreen", defaultValue: "Entire Screen", bundle: .localizedModule)
    }

    static func screenShareScreen(_ number: Int) -> String {
        String(localized: "browser.screenShare.screen", defaultValue: "Screen \(number)", bundle: .localizedModule)
    }

    static func screenShareMainScreen(_ number: Int) -> String {
        String(localized: "browser.screenShare.mainScreen", defaultValue: "Screen \(number) (Main)", bundle: .localizedModule)
    }

    static func screenShareSize(width: Int, height: Int) -> String {
        String(localized: "browser.screenShare.size", defaultValue: "\(width) × \(height)", bundle: .localizedModule)
    }

    static func screenShareMenuItem(_ title: String, detail: String) -> String {
        String(localized: "browser.screenShare.menuItem", defaultValue: "\(title) (\(detail))", bundle: .localizedModule)
    }

    /// The grant notice, the Settings variant: where to turn the helper on.
    static func helperCaptureNeeded(helper: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperNeeded",
                      defaultValue: "To share your screen, allow \(helper) in System Settings › Privacy & Security › Screen & System Audio Recording. \(app) doesn’t need to restart.",
                      bundle: .localizedModule)
    }

    static func helperCaptureStillOff(helper: String, origin: String) -> String {
        String(localized: "browser.screenShare.helperStillOff",
               defaultValue: "\(helper) still can’t record the screen, so \(origin) is waiting to share it. Turn on \(helper) in System Settings › Privacy & Security › Screen & System Audio Recording.",
               bundle: .localizedModule)
    }

    /// The grant notice, the Ask variant: the person's OK before macOS asks.
    static func helperCaptureAsk(helper: String, origin: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperAsk",
                      defaultValue: "\(origin) wants to share your screen. \(app) shares it through \(helper), which macOS asks you to allow once.",
                      bundle: .localizedModule)
    }

    static func helperCaptureSteps(helper: String, origin: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperSteps",
                      defaultValue: "Allow \(helper) to record the screen:\n1. In System Settings › Privacy & Security › Screen & System Audio Recording, turn on \(helper).\n2. Come back to \(app). \(origin) starts sharing, and \(app) doesn’t restart.",
                      bundle: .localizedModule)
    }

    static func helperCaptureStepsStillOff(helper: String, origin: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperStepsStillOff",
                      defaultValue: "\(helper) is still off, so \(origin) is waiting to share your screen:\n1. In System Settings › Privacy & Security › Screen & System Audio Recording, turn on \(helper).\n2. Come back to \(app).",
                      bundle: .localizedModule)
    }

    static func helperCaptureNotRunning(helper: String, origin: String) -> String {
        String(localized: "browser.screenShare.helperNotRunning", defaultValue: "\(origin) can’t share your screen: \(helper) didn’t start.",
               bundle: .localizedModule)
    }

    static var helperCaptureContinue: String {
        String(localized: "browser.screenShare.continue", defaultValue: "Continue", bundle: .localizedModule)
    }
}
