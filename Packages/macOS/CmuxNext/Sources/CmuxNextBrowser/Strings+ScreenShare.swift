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

    /// The grant notice, first: the person's OK before macOS asks for the helper.
    static func helperCaptureAsk(helper: String, origin: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperAsk",
                      defaultValue: "\(origin) wants to share your screen. \(app) shares it through \(helper), and macOS will ask you to allow it once.",
                      bundle: .localizedModule)
    }

    /// The grant notice after macOS asked: the steps to turn the helper on.
    static func helperCaptureSteps(helper: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperSteps",
                      defaultValue: "Allow \(helper) to record the screen:\n1. In System Settings › Privacy & Security › Screen & System Audio Recording, turn on \(helper).\n2. Come back to \(app) and choose what to share.",
                      bundle: .localizedModule)
    }

    static func helperCaptureStepsStillOff(helper: String, origin: String) -> String {
        let app = systemCaptureAppName
        return String(localized: "browser.screenShare.helperStepsStillOff",
                      defaultValue: "\(helper) still can’t record the screen, so \(origin) is waiting to share it:\n1. In System Settings › Privacy & Security › Screen & System Audio Recording, turn on \(helper).\n2. Come back to \(app) and choose what to share.",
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
