import AppKit
import CmuxNextBrowserImport
import CmuxNextCompat; import CmuxNextServer; import CmuxNextSettings
import LocalAuthentication

/// Device owner authentication (Touch ID, Apple Watch or the login password) right before a
/// secret leaves the store (passwords.md 1.4: one success covers one row for one action).
@MainActor
protocol DeviceOwnerAuthenticating: AnyObject {
    func authenticate(reason: String) async -> OwnerAnswer
}

@MainActor
private final class AuthContextBox {
    let context: LAContext
    init(_ context: LAContext) { self.context = context }
}

/// LocalAuthentication `deviceOwnerAuthentication`; `failed` when the Mac cannot evaluate it.
@MainActor
final class LocalDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
    func authenticate(reason: String) async -> OwnerAnswer {
        let context = LAContext()
        let contextBox = AuthContextBox(context)
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return .failed }
        return await OwnerAnswer.question(evaluate: { answered in
            contextBox.context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason, reply: answered)
        }, takeAway: { contextBox.context.invalidate() })
    }
}

/// The native layer the page never reaches: the reveal sheet, the pasteboard and the export
/// file picker. Each gets the secret only after the person approved and authenticated.
@MainActor
protocol PasswordSecretSurface: AnyObject {
    /// Shows the password in a native sheet over `anchor`; returns when the sheet closes.
    func reveal(_ secret: SecretBytes, site: String, username: String, anchor: NSView?) async
    /// Copies the password to the pasteboard (concealed, transient, cleared after a while).
    func copy(_ secret: SecretBytes)
    /// Asks where to write the export; nil when the person cancelled.
    func exportDestination(profileName: String, anchor: NSView?) async -> URL?
}

//END
