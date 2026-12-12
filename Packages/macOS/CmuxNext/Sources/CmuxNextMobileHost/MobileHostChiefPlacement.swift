import Foundation

/// Where this app's Chief owner listens (``IPhoneHostService/Dependencies/chief``).
public struct MobileHostChiefPlacement: Equatable, Sendable {
    /// `ChiefHome.session` of the app's Chief home.
    public var session: String
    /// The owner's socket, once the app is connected to it.
    public var socket: String?

    public init(session: String, socket: String?) {
        self.session = session
        self.socket = socket
    }
}
