import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextPhone

/// `phone.allowCamera`: Settings › iPhone Use's Camera button (and the palette). The live screen of a plugged-in
/// iPhone is the Computer Use helper's Camera capture, so the helper needs the Camera grant; this is the one way it is
/// asked for, and only from the person's own press: the palette, or the settings page's click, which reaches here as
/// `user` only when the HID system made it (`PageDescriptor.gestureActions` and `personBackedActions`). A page run
/// with no such click, and a run from the CLI, MCP, a script, another device or the control socket, is refused.
/// Never run automatically.
@MainActor
public struct IPhoneCameraActions {
    public init() {}

    public static func wire(into registry: ActionRegistry, phones: PhoneService) {
        registry.bindEffect("phone.allowCamera", effect: { [weak phones] invocation in
            guard isPersonsPress(invocation) else {
                return .refused(IPhoneUseStrings.allowCameraPersonOnly)
            }
            phones?.allowCamera(open: { NSWorkspace.shared.openInBackground($0) })
            return .done
        })
    }

    /// Whether `invocation` is the person's own press in this app (`user`: the palette, or the settings page's
    /// HID-backed click, which the page provider raises to `user`), and not a control socket call claiming it.
    nonisolated static func isPersonsPress(_ invocation: ActionInvocation) -> Bool {
        !invocation.viaControlSocket && invocation.origin == .user
    }
}
