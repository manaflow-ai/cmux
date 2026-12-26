import AVFoundation
import CmuxNextCompat
import CoreGraphics

/// Asks macOS for an upstream kind's permission. The pane calls it only from
/// the user's explicit per-kind action, never at launch.
@MainActor
public protocol RemoteUpstreamPermissions {
    /// True when the permission is granted (asking first when undetermined).
    func request(_ kind: RemoteUpstreamKind) async -> Bool
}

/// A permission provider supplied by the app that owns the pane.
///
/// RemoteView stays independent of the Screen Sharing helper target, while an app can route the
/// screen request through its stable helper identity instead of charging the main app's TCC grant.
@MainActor
public struct RemoteUpstreamPermissionsProvider: RemoteUpstreamPermissions {
    public typealias Request = @MainActor @Sendable (RemoteUpstreamKind) async -> Bool

    private let requestPermission: Request

    public init(request: @escaping Request) {
        requestPermission = request
    }

    public func request(_ kind: RemoteUpstreamKind) async -> Bool {
        await requestPermission(kind)
    }
}

/// The system prompts: microphone and camera through AVFoundation, screen
/// share through the screen recording permission.
public struct SystemUpstreamPermissions: RemoteUpstreamPermissions {
    public init() {}

    public func request(_ kind: RemoteUpstreamKind) async -> Bool {
        switch kind {
        case .microphone: await requestCaptureAccess(.audio)
        case .camera: await requestCaptureAccess(.video)
        // This app's own grant: the prompt shows once and the grant takes effect after a relaunch. No
        // capturer sends this Mac's screen upstream yet; one must run in the Screen Sharing helper
        // (plans/cmux-next/screen-sharing-helper.md) and ask the helper here, or it keeps the relaunch.
        case .screen: CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        }
    }
}
