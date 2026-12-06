#if DEBUG
public import AppKit
import CmuxNextDevices

/// DEBUG ONLY: the UI shell's MacScreen scene (Prototypes/UiLayerHost `cmux-ui-screen --shoot DIR --scene
/// mac-screen-home`, goal auto-ui-preview-under-60s): the real Screen Sharing page (``MacScreenHomeView``) with
/// the local sharing states and remote daemon readiness.
/// A push to CmuxNextMacScreen gets its before and after from these, built without the app.
@MainActor
public struct MacScreenUiScene {
    public init() {}
    static let viewing = MacScreenHomeSnapshot.Sharing(
        isSharing: true, busy: false, screenRecordingGranted: true, accessibilityGranted: true,
        session: .init(id: "s1", viewerID: "v1", viewerName: "Studio", scope: .view, connected: true), lastError: nil)
    static let missing = MacScreenHomeSnapshot.Sharing(
        isSharing: true, busy: false, screenRecordingGranted: false, accessibilityGranted: false, session: nil,
        lastError: nil)
    static let devices: [MacScreenHomeSnapshot.Device] = [
        .init(id: "dev-work-mac", name: "Work Mac", isPhone: false, online: false, macScreenShared: true,
              access: MacScreenAccess(.ask)),
        .init(id: "dev-studio", name: "Studio", isPhone: false, online: true, macScreenShared: true,
              access: MacScreenAccess(.ask)),
    ]
    static let readiness: [MacScreenHomeSnapshot.Device] = [
        .init(id: "studio", name: "Studio", isPhone: false, online: true, access: .init(.view),
              screenShare: .init(state: .granted, daemonId: "studio-daemon")),
        .init(id: "office", name: "Office Mac", isPhone: false, online: true, access: .init(.ask), platform: .macos,
              screenShare: .init(state: .needsGrant, missing: ["screen_recording"], daemonId: "office-daemon")),
        .init(id: "desk", name: "Desk Mac", isPhone: false, online: true, access: .init(.ask),
              screenShare: .init(state: .notInstalled, daemonId: "desk-daemon")),
        .init(id: "reading", name: "Reading Room", isPhone: false, online: false, access: .init(.ask),
              screenShare: .init(state: .granted, daemonId: "reading-daemon"), lastSeenAt: Date.now.addingTimeInterval(-1800)),
    ]

    /// Opens the scene's windows (each a new window: the shooter draws every window a scene opens) and returns what
    /// the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        var held: [AnyObject] = []
        let variants = [("Viewing", viewing, devices), ("Permissions missing", missing, devices),
                        ("Remote readiness", missing, readiness)]
        for (title, sharing, devices) in variants {
            let snapshot = MacScreenHomeSnapshot(devices: .list(devices), sharing: sharing,
                                                 keyboard: .init(enabled: false, needsAccessibility: false),
                                                 sharingLook: MacScreenTunables.sharingLook.value)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.title = "Screen Sharing: \(title)"
            window.isReleasedWhenClosed = false
            var actions = MacScreenHomeActions()
            actions.openGrant = { _, _, _ in }
            let home = MacScreenHomeView(host: MacScreenShareHost(), actions: actions)
            home.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
            home.autoresizingMask = [.width, .height]
            window.contentView = home
            window.orderFrontRegardless()
            home.resolveColors()
            home.build(snapshot)
            home.layoutPage()
            held.append(window)
        }
        return held
    }
}
#endif
