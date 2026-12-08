import Foundation

/// Where this app's Chief owner listens (``IPhoneHostService/Dependencies/chief``).
public struct MobileHostChiefPlacement: Equatable, Sendable {
    /// `ChiefHome.session` of the app's Chief home.
    public var session: String
    /// The owner's socket, once the app is connected to it.
    public var socket: String?
    /// The Chief runs on the app's own acpmux (`ChiefHome.usesAppAcpmux`), which holds the phone
    /// records: hostd names a phone on its Chief lane, so acpmux serves that phone's Chief by its
    /// Full access (T45). Off, the Chief's own acpmux has no phone records, and hostd leaves the
    /// lane to the owner as before.
    public var sharesAppAcpmux: Bool

    public init(session: String, socket: String?, sharesAppAcpmux: Bool = false) {
        self.session = session
        self.socket = socket
        self.sharesAppAcpmux = sharesAppAcpmux
    }
}
