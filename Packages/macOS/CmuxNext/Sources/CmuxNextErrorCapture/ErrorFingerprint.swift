/// The identity of a problem: FNV-1a 64 over its source, message template and top frame.
public struct ErrorFingerprint: Sendable, Hashable {
    /// 16 lowercase hex digits.
    public let hex: String

    private static let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)

    /// Hashes one problem's identity.
    /// - Parameters:
    ///   - source: The event source.
    ///   - template: The normalized message (``ErrorNormalizer/template(_:)``).
    ///   - topFrame: The top frame, or nil.
    public init(source: String, template: String, topFrame: String?) {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        Self.feed(source, into: &hash)
        Self.feedByte(0x1F, into: &hash)
        Self.feed(template, into: &hash)
        Self.feedByte(0x1F, into: &hash)
        if let topFrame {
            Self.feed(topFrame, into: &hash)
        }
        hex = String(unsafeUninitializedCapacity: 16) { buffer in
            var value = hash
            for offset in stride(from: 15, through: 0, by: -1) {
                buffer[offset] = Self.hexAlphabet[Int(value & 0x0F)]
                value >>= 4
            }
            return 16
        }
    }

    @inline(__always)
    private static func feedByte(_ byte: UInt8, into hash: inout UInt64) {
        hash ^= UInt64(byte)
        hash &*= 0x0000_0100_0000_01b3
    }

    @inline(__always)
    private static func feed(_ string: String, into hash: inout UInt64) {
        var copy = string
        copy.withUTF8 { buffer in
            for byte in buffer {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
        }
    }
}
