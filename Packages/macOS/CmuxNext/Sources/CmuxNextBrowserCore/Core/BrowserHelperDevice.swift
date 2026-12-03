public import Foundation

/// A page's camera, microphone or both, opened by the Screen Sharing helper, which macOS charges to the helper's own
/// Camera and Microphone access (`BrowserPromptKind.helperDeviceOff`; plans/cmux-next/browser-permissions-shared-helper.md
/// §7.3, §7.4).
public nonisolated enum BrowserHelperDevice: Hashable, Sendable {
    case camera
    case microphone
    case cameraAndMicrophone

    /// The System Settings list the person opens to turn the helper on: Camera first when both are off.
    public var settingsURL: URL? {
        (self == .microphone ? BrowserSystemCapture.microphone : .camera).settingsURL
    }

    /// The devices a page's permission question names (`.camera`, `.microphone`, `.cameraAndMicrophone`); nil for
    /// any other question.
    public init?(_ kind: BrowserPermissionKind) {
        switch kind {
        case .camera: self = .camera
        case .microphone: self = .microphone
        case .cameraAndMicrophone: self = .cameraAndMicrophone
        case .screenShare, .automaticDownloads, .location, .clipboard, .notifications: return nil
        }
    }

    /// The device when one of `camera` and `microphone` is meant, both when both are; nil for neither.
    public init?(camera: Bool, microphone: Bool) {
        switch (camera, microphone) {
        case (true, true): self = .cameraAndMicrophone
        case (true, false): self = .camera
        case (false, true): self = .microphone
        case (false, false): return nil
        }
    }

    /// Whether this names the camera; whether it names the microphone.
    public var hasCamera: Bool { self != .microphone }
    public var hasMicrophone: Bool { self != .camera }
}

/// Why a page cmux allowed gets no camera or microphone from the Screen Sharing helper, as the prompt bar tells it
/// (`BrowserPromptKind.helperDeviceOff`).
public nonisolated enum BrowserHelperDeviceOff: Hashable, Sendable {
    /// macOS keeps the helper's Camera or Microphone access off (the person said no, or turned it off).
    case denied
    /// The helper did not start or did not answer.
    case notRunning
}
