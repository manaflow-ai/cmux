public import Foundation

/// What the host fetches after the reader approves a markdown document's remote images. The host
/// fetch replaces `img-src https:`, so the page CSP stays strict. A document chose the URL, so the
/// fetch follows the network rules of ``GuardedRemoteFetch`` (https only, no URL credentials, no
/// `localhost` or `.local` names, every address public and the connection pinned to a checked one,
/// at most ``GuardedRemoteFetch/maximumRedirects`` redirects each checked the same way), image
/// types only, at most ``maximumBytes``.
public nonisolated struct RemoteImagePolicy {
    public nonisolated init() {}
    public static let maximumBytes = 10 * 1024 * 1024
    public static let timeout: Duration = .seconds(15)

    public static let imageTypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/avif", "image/svg+xml", "image/bmp",
        "image/x-icon", "image/vnd.microsoft.icon", "image/apng",
    ]

    private static let base64URLEncodeTable: [UInt8] = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
    )

    private static let base64URLDecodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for i in 0..<26 {
            table[Int(UInt8(ascii: "A")) + i] = UInt8(i)
            table[Int(UInt8(ascii: "a")) + i] = UInt8(i + 26)
        }
        for i in 0..<10 {
            table[Int(UInt8(ascii: "0")) + i] = UInt8(i + 52)
        }
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        table[Int(UInt8(ascii: "_"))] = 63
        return table
    }()

    /// The URL itself may be fetched (its resolved addresses are checked when it is fetched).
    public static func allows(_ url: URL) -> Bool { GuardedRemoteFetch.allows(url) }

    /// The normalized image type of a `Content-Type` value, nil for anything that is not an image.
    public static func imageType(_ value: String?) -> String? {
        guard var value else { return nil }
        return value.withUTF8 { bytes -> String? in
            let count = bytes.count
            var start = 0
            while start < count, bytes[start] == 0x3B { start += 1 }
            guard start < count else { return nil }
            var end = start
            while end < count, bytes[end] != 0x3B { end += 1 }
            while start < end, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
            while end > start, bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 { end -= 1 }
            guard start < end else { return nil }
            if bytes[start] >= 0x80 || bytes[end - 1] >= 0x80 {
                let trimmed = String(decoding: bytes[start..<end], as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces).lowercased()
                return imageTypes.contains(trimmed) ? trimmed : nil
            }
            let len = end - start
            guard len >= 9, len <= 24 else { return nil }
            // Check "image/" prefix (6 bytes) ASCII case-insensitively.
            guard (bytes[start] | 0x20) == 0x69,
                  (bytes[start + 1] | 0x20) == 0x6D,
                  (bytes[start + 2] | 0x20) == 0x61,
                  (bytes[start + 3] | 0x20) == 0x67,
                  (bytes[start + 4] | 0x20) == 0x65,
                  bytes[start + 5] == 0x2F else { return nil }
            let subStart = start + 6
            let subLen = len - 6
            switch subLen {
            case 3:
                if matchASCII(bytes, subStart, "png") { return "image/png" }
                if matchASCII(bytes, subStart, "gif") { return "image/gif" }
                if matchASCII(bytes, subStart, "bmp") { return "image/bmp" }
            case 4:
                if matchASCII(bytes, subStart, "jpeg") { return "image/jpeg" }
                if matchASCII(bytes, subStart, "webp") { return "image/webp" }
                if matchASCII(bytes, subStart, "avif") { return "image/avif" }
                if matchASCII(bytes, subStart, "apng") { return "image/apng" }
            case 6:
                if matchASCII(bytes, subStart, "x-icon") { return "image/x-icon" }
            case 7:
                if matchASCII(bytes, subStart, "svg+xml") { return "image/svg+xml" }
            case 18:
                if matchASCII(bytes, subStart, "vnd.microsoft.icon") { return "image/vnd.microsoft.icon" }
            default:
                break
            }
            return nil
        }
    }

    @inline(__always)
    private static func matchASCII(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int, _ lower: StaticString) -> Bool {
        lower.withUTF8Buffer { expected in
            for i in 0..<expected.count {
                let raw = bytes[offset + i]
                let normalized = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                if normalized != expected[i] { return false }
            }
            return true
        }
    }

    /// The URL as one path component: base64url without padding.
    public static func encode(_ url: URL) -> String {
        var raw = url.absoluteString
        return raw.withUTF8 { src in
            let n = src.count
            if n == 0 { return "" }
            let full = n / 3
            let rem = n - full * 3
            let outLen = full * 4 + (rem == 0 ? 0 : rem + 1)
            return Self.base64URLEncodeTable.withUnsafeBufferPointer { table in
                String(unsafeUninitializedCapacity: outLen) { dst in
                    var si = 0
                    var di = 0
                    let fullEnd = full * 3
                    while si < fullEnd {
                        let b0 = Int(src[si])
                        let b1 = Int(src[si + 1])
                        let b2 = Int(src[si + 2])
                        dst[di] = table[b0 >> 2]
                        dst[di + 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                        dst[di + 2] = table[((b1 & 0x0F) << 2) | (b2 >> 6)]
                        dst[di + 3] = table[b2 & 0x3F]
                        si += 3
                        di += 4
                    }
                    if rem == 1 {
                        let b0 = Int(src[si])
                        dst[di] = table[b0 >> 2]
                        dst[di + 1] = table[(b0 & 0x03) << 4]
                        di += 2
                    } else if rem == 2 {
                        let b0 = Int(src[si])
                        let b1 = Int(src[si + 1])
                        dst[di] = table[b0 >> 2]
                        dst[di + 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                        dst[di + 2] = table[(b1 & 0x0F) << 2]
                        di += 3
                    }
                    return di
                }
            }
        }
    }

    public static func decode(_ component: String) -> URL? {
        var copy = component
        let decoded: String?? = copy.withUTF8 { src in
            let n = src.count
            if n == 0 { return .some("") }
            for i in 0..<n where src[i] == 0x3D { return nil } // fallback for explicit "=" padding
            let rem = n & 3
            if rem == 1 { return .some(nil) }
            let outLen = (n >> 2) * 3 + (rem == 0 ? 0 : rem - 1)
            return Self.base64URLDecodeTable.withUnsafeBufferPointer { table in
                func decodeInto(_ dst: UnsafeMutableBufferPointer<UInt8>) -> String? {
                    var si = 0
                    var di = 0
                    let fullEnd = n - rem
                    while si < fullEnd {
                        let v0 = table[Int(src[si])]
                        let v1 = table[Int(src[si + 1])]
                        let v2 = table[Int(src[si + 2])]
                        let v3 = table[Int(src[si + 3])]
                        if (v0 | v1 | v2 | v3) >= 64 { return nil }
                        dst[di] = (v0 << 2) | (v1 >> 4)
                        dst[di + 1] = (v1 << 4) | (v2 >> 2)
                        dst[di + 2] = (v2 << 6) | v3
                        si += 4
                        di += 3
                    }
                    if rem == 2 {
                        let v0 = table[Int(src[si])]
                        let v1 = table[Int(src[si + 1])]
                        if (v0 | v1) >= 64 { return nil }
                        dst[di] = (v0 << 2) | (v1 >> 4)
                        di += 1
                    } else if rem == 3 {
                        let v0 = table[Int(src[si])]
                        let v1 = table[Int(src[si + 1])]
                        let v2 = table[Int(src[si + 2])]
                        if (v0 | v1 | v2) >= 64 { return nil }
                        dst[di] = (v0 << 2) | (v1 >> 4)
                        dst[di + 1] = (v1 << 4) | (v2 >> 2)
                        di += 2
                    }
                    return String(bytes: UnsafeBufferPointer(start: dst.baseAddress, count: di), encoding: .utf8)
                }
                if outLen <= 4096 {
                    return .some(withUnsafeTemporaryAllocation(of: UInt8.self, capacity: outLen, decodeInto))
                }
                var heap = [UInt8](repeating: 0, count: outLen)
                return .some(heap.withUnsafeMutableBufferPointer { decodeInto($0) })
            }
        }
        if let fast = decoded {
            guard let string = fast else { return nil }
            return URL(string: string)
        }
        var text = component.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text), let string = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: string)
    }
}
