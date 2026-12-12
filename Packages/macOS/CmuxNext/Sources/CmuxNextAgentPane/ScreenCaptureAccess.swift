public import AppKit
import CmuxNextCompat
public import CmuxNextDesign
import CoreGraphics
public import Foundation

/// macOS Screen Recording grant for `screencapture` child processes (`ScreenshotToChat`,
/// `AgentPaneCapture`): checks `CGPreflightScreenCaptureAccess`, asks macOS once via
/// `CGRequestScreenCaptureAccess` when off, and opens Privacy & Security › Screen & System Audio
/// Recording (`Privacy_ScreenCapture`). Tests inject stubs so headless runners never touch TCC.
public nonisolated struct ScreenCaptureAccess: Sendable {
    /// System Settings › Privacy & Security › Screen & System Audio Recording.
    public static var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    /// Whether macOS currently reports Screen Recording granted to this app (no prompt).
    public let preflight: @Sendable () -> Bool
    /// Asks macOS for Screen Recording (shows the system alert the first time; returns true only when already granted).
    public let request: @Sendable () -> Bool
    /// Opens Privacy & Security › Screen & System Audio Recording in System Settings.
    public let openSettings: @MainActor @Sendable () -> Void

    /// Opens Privacy & Security › Screen & System Audio Recording in System Settings.
    @MainActor public static func openSystemSettings() {
        if let url = settingsURL { _ = NSWorkspace.shared.openInForeground(url) }
    }

    public init(
        preflight: @escaping @Sendable () -> Bool,
        request: @escaping @Sendable () -> Bool,
        openSettings: @escaping @MainActor @Sendable () -> Void = ScreenCaptureAccess.openSystemSettings
    ) {
        self.preflight = preflight
        self.request = request
        self.openSettings = openSettings
    }

    /// Real macOS Screen Recording TCC access (`CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`).
    public static let system = ScreenCaptureAccess(
        preflight: { CGPreflightScreenCaptureAccess() },
        request: { CGRequestScreenCaptureAccess() }
    )

    /// Returns true when Screen Recording is granted (or granted immediately by `request()`).
    /// When off, triggers `request()` once so macOS can show its first-time TCC alert and register
    /// this app in System Settings, then returns false.
    public func ensureGranted() -> Bool {
        if preflight() { return true }
        return request()
    }

    /// Whether a failed `screencapture` run was caused by missing or revoked Screen Recording
    /// permission (e.g. revoked mid-session or TCC declined after preflight).
    public func indicatesPermissionDenied(stderr: String) -> Bool {
        if !preflight() { return true }
        let lowered = stderr.lowercased()
        return lowered.contains("declined tcc") || lowered.contains("screen recording")
    }
}

extension AgentPaneModel {
    /// The name System Settings lists this app under ("cmux NIGHTLY", "cmux", "cmux DEV <tag>").
    static var captureAppName: String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "cmux"
    }

    /// Shown when Screen Recording permission is off for cmux before or during a screen capture.
    static func capturePermissionDeniedMessage(appName: String = captureAppName) -> String {
        String(format: String(localized: "agentPane.capture.screenRecordingDenied",
                              defaultValue: "Screen Recording is off for %1$@. Turn it on in System Settings › Privacy & Security › Screen & System Audio Recording, then reopen %1$@.",
                              bundle: .localizedModule),
               appName)
    }

    /// The action button on the Screen Recording permission toast.
    static var captureOpenSettingsTitle: String {
        String(localized: "agentPane.capture.openSettings", defaultValue: "Open System Settings", bundle: .localizedModule)
    }
}

extension ScreenshotToChat {
    /// Brings `window` forward (when triggered via ⌃⌥⌘S from another app) and shows the actionable
    /// Screen Recording permission toast with an Open System Settings button. Returns true when a
    /// window was available to show the toast.
    @MainActor @discardableResult
    public static func presentPermissionDenied(
        in window: NSWindow?,
        toasts: CmuxToastCenter = .shared,
        access: ScreenCaptureAccess = .system,
        noActivate: Bool = WindowPlacement.noActivate
    ) -> Bool {
        guard let window else { return false }
        let route = FocusRoute(.person, "capture screenshot permission notice")
        route.makeKey(window, front: true)
        if !noActivate { route.activateApp() }
        let handle = toasts.show(permissionDeniedToast(), in: window)
        handle.onAction = { access.openSettings() }
        return true
    }
}
