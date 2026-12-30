/// Zero-Foundation lowercase hexadecimal encoding for byte sequences and CryptoKit digests.
///
/// Avoids per-byte `String(format: "%02x", byte)` Objective-C `NSString` format-string validation
/// and temporary `String` allocations across hot hashing, caching, and wire-identity paths.
public nonisolated struct HexEncoding {
    public nonisolated init() {}
    @inline(__always)
    private static func nibble(_ value: UInt8) -> UInt8 {
        value < 10 ? 48 &+ value : 87 &+ value
    }

    /// Lowercase ASCII hexadecimal string for every byte in `bytes`.
    public static func lowercase<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            out.append(nibble(byte >> 4))
            out.append(nibble(byte & 0x0f))
        }
        return String(decoding: out, as: UTF8.self)
    }
}
