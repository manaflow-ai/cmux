public import Foundation

/// The Computer Use helper's Camera grant, which a plugged-in iPhone's live screen needs (``IPhoneLiveCapture``; the
/// worker's `camera_status`). The raw values are the worker's (cmux-computer-use `iphone_capture::camera`).
public enum IPhoneCameraAccess: String, Sendable, Hashable, CaseIterable {
    case granted
    case notDetermined = "not_determined"
    case denied, restricted, unavailable
}

/// Settings › iPhone Use's Camera row: the grant as read, whether the person's Allow Camera is waiting on macOS's
/// dialog, and the one button the row offers. Nothing here asks macOS: the person's press of Allow Camera does
/// (`phone.allowCamera`, ``PhoneService/allowCamera(open:)``), and so does an agent's first iPhone Use action
/// (``PhoneService/askCameraForAgent()``).
public struct IPhoneCameraStatus: Sendable, Hashable {
    public enum Button: String, Sendable, Hashable {
        /// Asks macOS once (its dialog), while the grant was never decided.
        case allow
        /// Opens System Settings › Privacy & Security › Camera: macOS never asks again once Camera was turned off.
        case openSettings = "open_settings"
    }

    public var access: IPhoneCameraAccess
    /// The person pressed Allow Camera and macOS's dialog has not been answered yet.
    public var asking: Bool

    public init(access: IPhoneCameraAccess, asking: Bool = false) {
        self.access = access
        self.asking = asking
    }

    /// System Settings › Privacy & Security › Camera.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")

    public var button: Button? {
        guard !asking else { return nil }
        switch access {
        case .notDetermined: return .allow
        case .denied: return .openSettings
        case .granted, .restricted, .unavailable: return nil
        }
    }

    public var isReady: Bool { access == .granted }

    public var title: String { t("phone.camera.title", "Live screen") }

    /// The row's one line, in the person's words.
    public var line: String {
        if asking { return t("phone.camera.asking", "Answer the macOS dialog to allow Camera.") }
        switch access {
        case .granted:
            return t("phone.camera.granted", "On. Your iPhone’s screen shows live while it’s plugged in.")
        case .notDetermined:
            return t("phone.camera.notDetermined",
                     "Allow Camera so cmux can show your plugged-in iPhone’s screen live. Until then it shows still pictures.")
        case .denied:
            return t("phone.camera.denied",
                     "Camera is off for cmux. Turn on the cmux helper in Privacy & Security > Camera to see your iPhone’s screen live.")
        case .restricted:
            return t("phone.camera.restricted",
                     "This Mac doesn’t allow Camera for cmux, so your iPhone’s screen shows still pictures.")
        case .unavailable:
            return t("phone.camera.unavailable", "This Mac can’t show your iPhone’s screen live, so it shows still pictures.")
        }
    }

    /// The button's title, when the row offers one.
    public var buttonTitle: String? {
        switch button {
        case .allow?: return t("phone.camera.allow", "Allow Camera")
        case .openSettings?: return t("phone.camera.openSettings", "Open Camera Settings")
        case nil: return nil
        }
    }

    private func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
