import Foundation

extension DevSwitch {
    /// This phone answers its Macs' browser passkey requests with test keys of its own
    /// (CmuxMobileLive `MacPasskeyApprovals`). Off: the phone never asks for the service. A change
    /// counts from the next link.
    public static let passkeysTestKeys = DevSwitch("passkeys.testKeys", title: "Mac Passkeys (Test Keys)", default: "off", [
        "off": "Off", "on": "On (test keys)",
    ])
}
