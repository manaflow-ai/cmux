import Foundation
import Testing
@testable import CmuxRemoteWorkspace

/// The Android Emulator socket methods act on the Mac's own emulator and adb, so they are not
/// part of any remote flow. The relay policy denies every method it does not list; this pins
/// that for `android.*` so an allowlist change cannot expose them by accident.
@Suite("Remote relay denies Android Emulator methods")
struct RemoteRelayAndroidEmulatorDenialTests {
    private static let androidMethods = [
        "android.list", "android.open", "android.context", "android.tap", "android.long_press",
        "android.swipe", "android.type", "android.key", "android.screenshot", "android.ui",
        "android.foreground", "android.install", "android.stop"
    ]

    @Test("every android.* method is denied, with or without scoped IDs", arguments: androidMethods)
    func deniedByAuthorizationPolicy(method: String) {
        let owner = UUID()
        let surface = UUID()
        let scoped: [String: Any] = ["workspace_id": owner.uuidString, "surface_id": surface.uuidString]
        for parameters in [[:], scoped] as [[String: Any]] {
            let decision = RemoteRelayAuthorizationPolicy().validate(
                method: method, parameters: parameters, ownerWorkspaceID: owner, surfaceIDs: [surface]
            )
            #expect(decision != .allowed)
        }
    }

    @Test("capability discovery never advertises android.* to a relay caller")
    func notAdvertised() {
        let permitted = RemoteRelayCommandPolicy().permittedMethods(
            from: Self.androidMethods + ["system.ping", "workspace.list"]
        )
        #expect(permitted.allSatisfy { !$0.hasPrefix("android.") })
        #expect(permitted == ["system.ping", "workspace.list"])
    }
}
