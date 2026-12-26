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

/// The phone the browser offers in its passkey dialog.
@MainActor
public enum CEFPhonePasskeyRoute {
    /// Offers `phone` while it listens: tabs a person drives then send their passkey requests to cmux (fork
    /// API 45), and go back to Chromium's own passkey UI when it stops. On a fork without the API nothing changes.
    public static func follow(_ phone: any CEFPhonePasskeys) { CEFWebAuthnPrompts.shared.follow(phone) }
}
