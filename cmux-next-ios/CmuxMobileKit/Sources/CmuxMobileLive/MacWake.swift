import Foundation
import struct CmuxMobileModel.MacStarts

/// A phone's request that a Mac start cmux (PROTOCOL.md "Starting cmux from a phone", "Wake"): signed
/// with the phone's identity key over the documented bytes. The service only forwards it; the Mac's
/// standby helper checks the signature against the phones that Mac paired.
public struct MacWake: Equatable, Sendable {
    public var macID: String
    public var phoneID: String
    public var issuedAtMs: Int64
    /// 16 random bytes as 32 lowercase hex digits.
    public var nonce: String

    public init(macID: String, phoneID: String, issuedAtMs: Int64, nonce: String) {
        self.macID = macID
        self.phoneID = phoneID
        self.issuedAtMs = issuedAtMs
        self.nonce = nonce
    }

    /// A wake for now with a fresh nonce.
    public static func now(macID: String, phoneID: String, at date: Date = Date()) -> MacWake {
        var generator = SystemRandomNumberGenerator()
        let nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        return MacWake(macID: macID, phoneID: phoneID, issuedAtMs: Int64((date.timeIntervalSince1970 * 1000).rounded(.down)), nonce: nonce)
    }

    /// The bytes the identity key signs: `cmux-mobile wake v1\n<mac>\n<phone>\n<issuedAtMs>\n<nonce>`: the Mac's
    /// id as the service lists it (the id the Mac registered) and the phone's lowercased, as the Mac's helper
    /// builds them (`standby.rs` `wake_message`).
    public var message: Data {
        Data("cmux-mobile wake v1\n\(macID)\n\(phoneID.lowercased())\n\(issuedAtMs)\n\(nonce)".utf8)
    }

    /// The `POST /v1/devices/:id/wake` body with `signature` (raw `r || s`).
    public func body(signature: Data) -> [String: Any] {
        ["phoneDeviceId": phoneID.lowercased(), "issuedAtMs": issuedAtMs, "nonce": nonce,
         "signature": signature.map { String(format: "%02x", $0) }.joined()]
    }

    /// The Mac's answer.
    public struct Reply: Decodable, Equatable, Sendable {
        /// `starting`, `running`, `refused` or `sent` (the Mac did not answer in time).
        public var result: String
        public var reason: String?

        public init(result: String, reason: String? = nil) {
            self.result = result
            self.reason = reason
        }

        /// What the phone shows next: nil keeps it starting until the Mac comes online.
        public var failure: MacStarts.Failure? {
            switch result {
            case "starting", "running", "sent": nil
            default: .refused(reason)
            }
        }
    }

    /// What a failed request means for the phone: the Mac's helper is gone (`409 standby.unavailable`), the
    /// service refused it (`403`, `404`, or `429` for too many starts), or the request did not get through (the
    /// only failure ``LiveCoordinator`` retries on its own).
    public static func failure(_ error: any Error) -> MacStarts.Failure {
        if let failure = error as? LiveAPI.Failure {
            if failure.status == 409 { return .unavailable }
            if failure.status == 429 { return .refused("rate_limited") }
            if failure.status == 403 || failure.status == 404 { return .refused(failure.code) }
        }
        return .unreachable
    }
}

extension LiveAPI {
    /// `POST /v1/devices/:id/wake`: asks the Mac's standby helper to start cmux (`mac-standby-v1`).
    public func wakeMac(_ wake: MacWake, signature: Data) async throws -> MacWake.Reply {
        let data = try await call("POST", "v1/devices/\(wake.macID)/wake", body: wake.body(signature: signature))
        return try JSONDecoder().decode(MacWake.Reply.self, from: data)
    }
}
