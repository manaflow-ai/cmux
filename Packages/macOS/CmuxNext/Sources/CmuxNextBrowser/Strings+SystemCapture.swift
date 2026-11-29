import Foundation

// macOS keeps a capture grant off for cmux (`BrowserPromptKind.systemCaptureOff`, BrowserSystemCaptureGate).
extension Strings {
    /// The name System Settings lists this app under ("cmux NEXT", "cmux DEV <tag>").
    static var systemCaptureAppName: String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "cmux"
    }

    static func systemCaptureOff(_ capture: BrowserSystemCapture, origin: String) -> String {
        let app = systemCaptureAppName
        return switch capture {
        case .screenRecording:
            String(localized: "browser.systemCapture.screenRecording",
                   defaultValue: "\(origin) can’t share your screen: Screen Recording is off for \(app). Turn on \(app) in System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen \(app).",
                   bundle: .localizedModule)
        case .camera:
            String(localized: "browser.systemCapture.camera",
                   defaultValue: "\(origin) can’t use your camera: camera access is off for \(app). Turn on \(app) in System Settings › Privacy & Security › Camera.",
                   bundle: .localizedModule)
        case .microphone:
            String(localized: "browser.systemCapture.microphone",
                   defaultValue: "\(origin) can’t use your microphone: microphone access is off for \(app). Turn on \(app) in System Settings › Privacy & Security › Microphone.",
                   bundle: .localizedModule)
        }
    }

    static var systemCaptureOpenSettings: String {
        String(localized: "browser.systemCapture.openSettings", defaultValue: "Open System Settings", bundle: .localizedModule)
    }

    static var systemCaptureNotNow: String {
        String(localized: "browser.systemCapture.notNow", defaultValue: "Not Now", bundle: .localizedModule)
    }
}
