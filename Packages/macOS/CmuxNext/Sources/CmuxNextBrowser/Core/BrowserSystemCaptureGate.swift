import AppKit
import AVFoundation
import CmuxNextCompat
import CoreGraphics
import Foundation

/// Whether macOS lets cmux itself use a capture device (`BrowserSystemCapture`).
enum BrowserSystemCaptureStatus: Equatable, Sendable {
    case granted
    /// macOS has not asked yet (camera, microphone), or cannot tell (Screen Recording: macOS
    /// answers only "granted" or "not", so a refusal reads the same as never asked).
    case notDetermined
    case denied
}

/// macOS's privacy grants for cmux; tests replace it.
@MainActor protocol BrowserSystemCaptureAccess {
    func status(_ capture: BrowserSystemCapture) -> BrowserSystemCaptureStatus
    /// Asks macOS for Screen Recording (its own alert, shown only the first time it ever asks).
    /// macOS answers at once: true only when already granted, false while its alert is up.
    func requestScreenRecording() -> Bool
    /// Asks macOS for the camera or microphone (its alert, the first time); true when granted.
    func requestDevice(_ capture: BrowserSystemCapture) async -> Bool
    /// The person's click on Open System Settings.
    func openSettings(_ capture: BrowserSystemCapture)
}

/// The macOS grants behind a page's camera, microphone and screen share, checked before the
/// engine starts capturing (#66672). Chromium and WebKit capture in cmux's own process, so with
/// Screen Recording off a Chromium getDisplayMedia() that the prompt bar allowed failed inside
/// ScreenCaptureKit ("Failed getShareableContent"; Meet: "Can't share your screen: Something went
/// wrong"), and nothing ever asked macOS or said where the switch is. Chrome checks the same
/// grants first (system_permission_settings); CEF has no such check.
///
/// The first time, macOS's own alert asks. When the grant is still off, the tab's prompt bar
/// says so, names the System Settings list (and, for Screen Recording, that cmux must quit and
/// reopen) and opens it on Open System Settings.
@MainActor struct BrowserSystemCaptureGate {
    /// The gate every tab uses (macOS's real grants); tests build their own with a fake access.
    static let shared = BrowserSystemCaptureGate(access: MacSystemCaptureAccess())

    let access: any BrowserSystemCaptureAccess

    /// Puts a notice in the tab's prompt bar (`.systemCaptureOff`). The tab's pending prompts are
    /// passed beside it, so a page that asks again does not stack a second copy.
    typealias Notify = @MainActor (_ kind: BrowserPromptKind, _ answer: @escaping (BrowserPromptResponse) -> Void) -> Void

    /// Screen share: true when macOS lets cmux record the screen now. Otherwise asks macOS (its
    /// alert shows only the first time), tells the person how to turn it on, and returns false:
    /// the page's request is refused rather than granted into a capture that cannot start.
    func allowsScreenShare(pending prompts: [BrowserPrompt], notify: Notify) -> Bool {
        guard access.status(.screenRecording) != .granted else { return true }
        if access.requestScreenRecording() { return true }
        tell(.screenRecording, pending: prompts, notify: notify)
        return false
    }

    /// Camera and microphone, after the page was allowed: asks macOS for each grant it has not
    /// asked yet, tells the person about each one that is off, then `proceed`s. The page's answer
    /// stays the site's (Chromium would store a Deny against the site, which would outlive the
    /// macOS fix); a device macOS refuses just fails to start, like in Chrome.
    func prepareDevices(for kind: BrowserPermissionKind, pending prompts: @escaping @MainActor () -> [BrowserPrompt],
                        notify: @escaping Notify, proceed: @escaping @MainActor () -> Void) {
        let captures = BrowserSystemCapture.needed(by: kind).filter { $0 != .screenRecording }
        if Self.allGranted(captures, by: access) {
            proceed()
            return
        }
        Self.ask(captures, by: access, pending: prompts, notify: notify, proceed: proceed)
    }

    // The steps below are static functions with plain loops, not closures over the gate: Swift
    // 6.3.3's SendNonSendable pass crashed (signal 6, map::at in its region analysis) on the
    // Linux Release build when `prepareDevices` held the loop and its captures itself.

    private static func allGranted(_ captures: [BrowserSystemCapture], by access: any BrowserSystemCaptureAccess) -> Bool {
        for capture in captures where access.status(capture) != .granted { return false }
        return true
    }

    private static func ask(_ captures: [BrowserSystemCapture], by access: any BrowserSystemCaptureAccess,
                            pending prompts: @escaping @MainActor () -> [BrowserPrompt],
                            notify: @escaping Notify, proceed: @escaping @MainActor () -> Void) {
        // task-owner: one wait on macOS's own camera/microphone alert; the page's request waits on it, nothing to cancel
        Task { await askEach(captures, by: access, pending: prompts, notify: notify, proceed: proceed) }
    }

    private static func askEach(_ captures: [BrowserSystemCapture], by access: any BrowserSystemCaptureAccess,
                                pending prompts: @MainActor () -> [BrowserPrompt],
                                notify: Notify, proceed: @MainActor () -> Void) async {
        for capture in captures {
            let granted = await isGranted(capture, by: access)
            if !granted { Self(access: access).tell(capture, pending: prompts(), notify: notify) }
        }
        proceed()
    }

    /// Granted already, or granted now by macOS's own alert when it has not asked yet.
    private static func isGranted(_ capture: BrowserSystemCapture, by access: any BrowserSystemCaptureAccess) async -> Bool {
        let status = access.status(capture)
        if status == .granted { return true }
        if status == .notDetermined { return await access.requestDevice(capture) }
        return false
    }

    private func tell(_ capture: BrowserSystemCapture, pending prompts: [BrowserPrompt], notify: Notify) {
        let kind = BrowserPromptKind.systemCaptureOff(capture)
        guard !prompts.contains(where: { !$0.isResolved && $0.kind == kind }) else { return }
        let access = access
        notify(kind) { response in
            if response == .accept { access.openSettings(capture) }
        }
    }
}

/// The real grants: `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess` for Screen
/// Recording (the Info.plist's NSScreenCaptureUsageDescription), `AVCaptureDevice` for camera and
/// microphone (NSCameraUsageDescription, NSMicrophoneUsageDescription and the device
/// entitlements).
@MainActor struct MacSystemCaptureAccess: BrowserSystemCaptureAccess {
    func status(_ capture: BrowserSystemCapture) -> BrowserSystemCaptureStatus {
        switch capture {
        case .screenRecording: return CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
        case .camera: return Self.status(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone: return Self.status(AVCaptureDevice.authorizationStatus(for: .audio))
        }
    }

    func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    func requestDevice(_ capture: BrowserSystemCapture) async -> Bool {
        switch capture {
        case .camera: await AVCaptureDevice.requestAccess(for: .video)
        case .microphone: await AVCaptureDevice.requestAccess(for: .audio)
        case .screenRecording: requestScreenRecording()
        }
    }

    func openSettings(_ capture: BrowserSystemCapture) {
        guard let url = capture.settingsURL else { return }
        NSWorkspace.shared.openInForeground(url)
    }

    private static func status(_ status: AVAuthorizationStatus) -> BrowserSystemCaptureStatus {
        switch status {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }
}
