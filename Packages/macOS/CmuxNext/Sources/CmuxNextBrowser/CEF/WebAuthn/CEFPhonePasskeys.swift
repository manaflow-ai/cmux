import CmuxNextCompat
import Foundation

/// An approved iPhone that can answer a page's passkey request (the App's iPhone host).
@MainActor
public protocol CEFPhonePasskeys: AnyObject, Sendable {
    /// A phone would show a request now; observed.
    var isListening: Bool { get }
    /// The `{Registration,Authentication}ResponseJSON` the phone made, nil when it made none.
    /// Cancelling the task closes the phone's sheet.
    func credential(for request: CEFPhonePasskeyRequest) async -> String?
}

/// What the phone is asked: Chromium's facts about the request and the page's options.
public nonisolated struct CEFPhonePasskeyRequest: Sendable, Equatable {
    /// Make a passkey; false: sign in with one.
    public let creates: Bool
    public let origin: String
    public let rpID: String
    /// The frame has another origin than one above it.
    public let crossOrigin: Bool
    public let optionsJSON: String
}

extension CEFEngine {
    /// Offers `phone` in the passkey dialog while it listens: tabs a person drives then send their passkey
    /// requests to cmux (fork API 45), and go back to Chromium's own passkey UI when it stops. On a fork
    /// without the API nothing changes.
    public func followPhonePasskeys(_ phone: any CEFPhonePasskeys) {
        followingPhonePasskeys?.cancel()
        // task-owner: the engine keeps it for its life; one pass each time the phone starts or stops listening.
        followingPhonePasskeys = Task { [webAuthn] in
            for await listening in ObservationStream({ phone.isListening }) { webAuthn.setPhone(listening ? phone : nil) }
        }
    }
}

extension CEFTab {
    /// Sends this tab's passkey requests to cmux (`CMUX_WEBAUTHN_MODE_DELEGATE`) while a phone can answer them,
    /// else to Chromium's own UI. A tab an agent acts in stays refused (``applyWebAuthnRefusal()``).
    func applyPasskeyRoute() {
        guard !webAuthnRefused, let browserID, runtime.state == .ready, let shim = runtime.shim else { return }
        guard runtime.passkeysAskPhone else {
            _ = shim.setWebAuthnMode(browserID, 0)
            return
        }
        guard let delegate = shim.webAuthnDelegateTab, delegate(browserID) == 1 else {
            return runtime.logger.error("passkeys: browser \(browserID, privacy: .public) keeps Chromium's passkey UI (fork without API 45)")
        }
    }
}
