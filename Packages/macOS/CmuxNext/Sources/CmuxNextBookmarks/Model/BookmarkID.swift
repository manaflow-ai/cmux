public import Foundation

/// Bookmark ids: `bm_` and 32 lowercase hex digits, minted by the writer.
public nonisolated enum BookmarkID {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public static func make() -> String {
        let uuid = UUID().uuid
        var out = [UInt8](repeating: 0, count: 35)
        out[0] = 0x62 // 'b'
        out[1] = 0x6D // 'm'
        out[2] = 0x5F // '_'
        withUnsafeBytes(of: uuid) { bytes in
            for i in 0..<16 {
                let b = bytes[i]
                out[3 + i * 2] = Self.hexDigits[Int(b >> 4)]
                out[4 + i * 2] = Self.hexDigits[Int(b & 0x0F)]
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func isValid(_ id: String) -> Bool {
        let utf8 = id.utf8
        guard utf8.count == 35 else { return false }
        var idx = utf8.startIndex
        guard utf8[idx] == 0x62 else { return false }
        idx = utf8.index(after: idx)
        guard utf8[idx] == 0x6D else { return false }
        idx = utf8.index(after: idx)
        guard utf8[idx] == 0x5F else { return false }
        idx = utf8.index(after: idx)
        while idx < utf8.endIndex {
            let b = utf8[idx]
            guard (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) else { return false }
            idx = utf8.index(after: idx)
        }
        return true
    }
}

/// Milliseconds since 1970, the wire and file representation of times.
public nonisolated enum BookmarkTime {
    public static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    public static func date(ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
}
