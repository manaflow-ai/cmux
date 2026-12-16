import Foundation

/// One Mac's widget slice as `GET /v1/widget-snapshot/:deviceId` returns it (PROTOCOL.md
/// "Widget push"): the Mac sealed the slice JSON to this phone's push key and signed the box
/// with its identity key. The Worker sees only the ids, the seq and ciphertext. The widget
/// extension opens it with the same key and trust record a sealed push uses.
public struct SealedWidgetSlice: Codable, Sendable, Equatable {
    /// The longest box the Mac sends (base64url characters).
    public static let maxBox = 49152

    public var mac: String
    public var seq: UInt64
    public var box: String
    public var sig: String
    /// When the Worker stored it (ISO 8601), for logs only.
    public var storedAt: String?

    public init(mac: String, seq: UInt64, box: String, sig: String, storedAt: String? = nil) {
        self.mac = mac
        self.seq = seq
        self.box = box
        self.sig = sig
        self.storedAt = storedAt
    }

    /// The bytes the Mac identity key signs.
    public static func signedMessage(mac: String, phone: String, seq: UInt64, box: String) -> Data {
        PushSeal.joined("cmux-mobile-widget-v1", [mac, phone, String(seq), box])
    }

    /// Checks the signature against the Mac's pinned key and opens the box with this phone's
    /// push key: the slice JSON. A sealed push's checks, with the widget context.
    public func open(trust: PushTrust?, keys: PushKeys) throws -> Data {
        guard let trust, let pinned = trust.macs[mac.lowercased()] else { throw SealedPush.Failure.unknownMac }
        guard box.count <= Self.maxBox else { throw SealedPush.Failure.unopened }
        guard PushSignature.verify(key: pinned.identityKey, signature: sig,
                                   message: Self.signedMessage(mac: mac, phone: trust.phone, seq: seq, box: box)) else {
            throw SealedPush.Failure.badSignature
        }
        do {
            return try keys.open(box, user: trust.user, context: PushSeal.widgetContext(mac: mac, phone: trust.phone, seq: seq))
        } catch {
            throw SealedPush.Failure.unopened
        }
    }
}
