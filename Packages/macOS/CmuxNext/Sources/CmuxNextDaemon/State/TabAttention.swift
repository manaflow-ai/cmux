import CryptoKit
import Foundation

/// An agent's "needs you here" mark on a tab (`extra.attention`, tab-attention-v1): the one
/// line the person reads, and when the agent asked.
public struct TabAttention: Sendable, Hashable {
    public var reason: String
    /// Milliseconds since 1970 on the daemon's clock, for display and ordering only.
    public var atMs: UInt64
    /// Owner-issued identity. New daemons persist a 32-character lowercase hex token.
    public var requestID: String?

    public init(reason: String, atMs: UInt64, requestID: String? = nil) {
        self.reason = reason
        self.atMs = atMs
        self.requestID = requestID.flatMap { Self.validRequestID($0) ? $0 : nil }
    }

    /// The mark in a tab's `extra.attention` (`{reason, at_ms, request_id}`); nil when absent or malformed.
    public init?(_ value: JSONValue?) {
        guard let reason = value?["reason"]?.stringValue, !reason.isEmpty,
              let atMs = value?["at_ms"]?.doubleValue.flatMap({ UInt64(exactly: $0) }) else { return nil }
        let requestID = value?["request_id"]?.stringValue
        if value?["request_id"] != nil {
            guard let requestID, Self.validRequestID(requestID) else { return nil }
        }
        self.init(reason: reason, atMs: atMs, requestID: requestID)
    }

    public static func validRequestID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func hexNibble(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? 48 &+ nibble : 87 &+ nibble
    }

    /// The first 8 bytes of SHA-256 of `machine`, in lowercase hex without `NSString` format bridging.
    public static func machineDigest(_ machine: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for byte in SHA256.hash(data: Data(machine.utf8)).prefix(8) {
            bytes.append(hexNibble(byte >> 4))
            bytes.append(hexNibble(byte & 0x0f))
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The machine (of `daemons`) and tab id that row key `key` names; nil for a key that names
    /// no connected machine.
    public static func locate<Daemon>(_ key: String, in daemons: [Daemon], machineID: (Daemon) -> String) -> (daemon: Daemon, tab: String, requestID: String)? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, Self.validRequestID(String(parts[1])) else { return nil }
        let digest = parts[0], tab = String(parts[2])
        guard !tab.isEmpty, let daemon = daemons.first(where: { Self.machineDigest(machineID($0)) == digest }) else { return nil }
        return (daemon, tab, String(parts[1]))
    }
}
