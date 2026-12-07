public import Foundation

/// A capability a page asked for.
public nonisolated enum BrowserPermissionKind: Hashable, Sendable {
    case camera
    case microphone
    case cameraAndMicrophone
    /// The page's screen share (getDisplayMedia): asked every time, never remembered.
    case screenShare
    /// A second download without a fresh user gesture
    /// (`AutomaticDownloadPolicy`): Allow or Block, remembered for the site.
    case automaticDownloads
    /// The device's location (Geolocation API): Block or Allow, remembered
    /// for the site.
    case location
    /// Access to the system clipboard, remembered for the site.
    case clipboard
    /// Web notifications (WebKit tabs): Block or Allow, remembered for the site.
    case notifications
    /// Access to devices on the user's local network (Local Network Access).
    case localNetwork
    /// Access to services running on this device (127.0.0.1 / ::1 loopback).
    case loopbackNetwork
}

/// A macOS privacy grant cmux itself needs before a page's capture can work: Chromium and WebKit
/// capture in cmux's own process, so a page's camera, microphone or screen share fails while
/// macOS keeps the grant off (Privacy & Security), whatever the page was allowed.
public nonisolated enum BrowserSystemCapture: Hashable, Sendable, CaseIterable {
    case camera
    case microphone
    /// Screen & System Audio Recording (getDisplayMedia's screen and system audio).
    case screenRecording

    /// The Privacy & Security list in System Settings where the person turns cmux on.
    public var settingsURL: URL? {
        let anchor = switch self {
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .screenRecording: "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    /// Whether a change of the grant reaches cmux only after it quits and reopens (macOS reads
    /// Screen Recording once per launch; camera and microphone apply at once).
    public var needsRelaunch: Bool { self == .screenRecording }

    /// The grants a page's request needs from macOS.
    public static func needed(by kind: BrowserPermissionKind) -> [BrowserSystemCapture] {
        switch kind {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        case .screenShare: [.screenRecording]
        case .automaticDownloads, .location, .clipboard, .notifications, .localNetwork, .loopbackNetwork: []
        }
    }
}

/// What a prompt asks the user.
public nonisolated enum BrowserPromptKind: Hashable, Sendable {
    case permission(BrowserPermissionKind)
    case alert(message: String)
    case confirm(message: String)
    case textInput(message: String, defaultText: String?)
    /// HTTP authentication (Basic, Digest, NTLM): a user name and password
    /// for `host` (`realm` is the server's text, when it sends one).
    case credentials(host: String, realm: String?)
    /// A link to another app (`BrowserExternalApps`): open `scheme` links in
    /// the app named `app`? Answered `.allowOnce` (Open), `.allow` (Open,
    /// always for the site) or `.cancel`.
    case openExternalApp(app: String, scheme: String)
    /// A page sent the tab to `scheme` with no gesture (a sign-in's return by
    /// redirect or script, `BrowserExternalApps`) and no app on this Mac opens
    /// it: told, not asked, so the flow never just stops (Safari's "can't open
    /// the page" alert). Answered `.accept` (OK).
    case noAppForScheme(scheme: String)
    /// macOS keeps `capture` off for cmux, so the page's camera, microphone or screen share
    /// cannot work (`BrowserSystemCaptureGate`): told, with the System Settings list one click
    /// away. Answered `.accept` (Open System Settings) or `.cancel` (Not Now).
    case systemCaptureOff(BrowserSystemCapture)
    /// The page's screen share, captured by the Screen Sharing helper `helper` (its name as System Settings lists
    /// it): the person picks a display or window from `sources` (answered `.source(id)`) or refuses (`.deny`).
    /// `justGranted` when the helper's grant came on while the page waited.
    case screenShareSources(helper: String, sources: [BrowserCaptureSource], justGranted: Bool)
    /// The Screen Sharing helper `helper` may not record the screen yet, so a page's screen share waits, or the
    /// helper did not start (`.notRunning`): answered `.accept` (Continue, Open System Settings, OK) or `.cancel`
    /// (Don't Allow, Not Now).
    case helperCaptureOff(helper: String, stage: BrowserHelperGrantStage)
    /// The page was allowed its location, but the Screen Sharing helper `helper`, which reads it, cannot
    /// (`reason`): told, with System Settings one click away. Answered `.accept` (Open System Settings, or OK when
    /// the helper did not start) or `.cancel` (Not Now).
    case helperLocationOff(helper: String, reason: BrowserHelperLocationOff)
    /// Chromium's password manager asks to save (or, with `update`, to
    /// replace) the sign-in a person submitted (fork API 20). Answered
    /// `.accept` (Save / Update), `.deny` (never for the site) or `.cancel`
    /// (Not Now). The password itself never leaves Chromium.
    case savePassword(username: String, update: Bool)
    /// Email verification AutoFill (plans/cmux-next/email-verification-autofill/DESIGN.md):
    /// the code or link of a verification email from the page's own site, shown in native
    /// chrome the page cannot read. Answered `.accept` (Fill Code), `.allowOnce` (Open Link)
    /// or `.cancel` (Not Now). Never answered for an agent, never submits the form.
    case verificationOffer(VerificationOffer)
    /// The page's beforeunload asks before it unloads (Chrome's "Leave
    /// site?", "Reload site?" with `isReload`). Answered `.accept` (Leave or
    /// Reload) or `.cancel` (Cancel: the page stays). Never answered for an agent.
    case beforeUnload(isReload: Bool)
    /// ClickFix clipboard warning (CMUX-2524): a public web page placed a
    /// suspicious shell command on the clipboard. Answered `.accept` (Clear
    /// Clipboard, default prominent) or `.cancel` (Keep Anyway).
    case clickFixWarning(preview: String)

    /// A beforeunload question (`beforeUnload`).
    public var isBeforeUnload: Bool {
        if case .beforeUnload = self { true } else { false }
    }
}

/// The user's answer to a prompt.
public nonisolated enum BrowserPromptResponse: Hashable, Sendable {
    /// Permission: "Allow while visiting the site" (remembered for the origin).
    case allow
    /// Permission: "Allow this time" (this page load only, not remembered).
    case allowOnce
    /// Permission: "Never allow" (remembered as blocked).
    case deny
    /// Alert or confirm accepted.
    case accept
    /// Confirm or text input cancelled.
    case cancel
    case text(String)
    /// Credentials prompt submitted.
    /// `remember`: the user checked "Remember password".
    case credentials(user: String, password: String, remember: Bool = false)
    /// Screen share: the display or window picked (a ``BrowserCaptureSource/id``).
    case source(String)
}
