import Foundation

/// Constructable lookup-table codec for Base64URL JWT payloads and RFC 4648 lowercase base32 handles.
struct CodeRouterCodecScanner: Sendable {
    init() {}

    // 256-entry Base64 / Base64URL lookup: 0...63 value, 64 for "=", 255 for invalid.
    private static let base64DecodeLUT: [UInt8] = {
        var table = [UInt8](repeating: 255, count: 256)
        for c in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[Int(c)] = c - UInt8(ascii: "A") }
        for c in UInt8(ascii: "a")...UInt8(ascii: "z") { table[Int(c)] = c - UInt8(ascii: "a") + 26 }
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = c - UInt8(ascii: "0") + 52 }
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        table[Int(UInt8(ascii: "_"))] = 63
        table[Int(UInt8(ascii: "="))] = 64
        return table
    }()

    /// Decodes a Base64URL (or Base64) UTF-8 slice with automatic padding,
    /// matching `replacingOccurrences("-", "+").replacingOccurrences("_", "/")`
    /// + `=` padding + `Data(base64Encoded:)`.
    func decodeBase64URL(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Data? {
        let rawLen = end - start
        if rawLen == 0 { return Data() }
        let rem = rawLen & 3
        if rem == 1 { return nil }
        let paddedLen = rawLen + ((4 - rem) & 3)
        let lut = Self.base64DecodeLUT
        let fullQuantaEnd = start + paddedLen - 4
        var out = Data(count: (paddedLen >> 2) * 3)
        let written: Int = out.withUnsafeMutableBytes { rawOut in
            guard let dst = rawOut.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            var i = start
            var o = 0
            while i < fullQuantaEnd {
                let v0 = lut[Int(buf[i])], v1 = lut[Int(buf[i + 1])]
                let v2 = lut[Int(buf[i + 2])], v3 = lut[Int(buf[i + 3])]
                if (v0 | v1 | v2 | v3) >= 64 { return -1 }
                dst[o] = (v0 &<< 2) | (v1 &>> 4)
                dst[o + 1] = (v1 &<< 4) | (v2 &>> 2)
                dst[o + 2] = (v2 &<< 6) | v3
                i += 4; o += 3
            }
            let v0 = lut[Int(buf[i])], v1 = lut[Int(buf[i + 1])]
            let v2: UInt8 = (i + 2 < end) ? lut[Int(buf[i + 2])] : 64
            let v3: UInt8 = (i + 3 < end) ? lut[Int(buf[i + 3])] : 64
            if v0 >= 64 || v1 >= 64 { return -1 }
            if v2 == 64 {
                guard v3 == 64 else { return -1 }
                dst[o] = (v0 &<< 2) | (v1 &>> 4)
                return o + 1
            }
            if v2 >= 64 { return -1 }
            if v3 == 64 {
                dst[o] = (v0 &<< 2) | (v1 &>> 4)
                dst[o + 1] = (v1 &<< 4) | (v2 &>> 2)
                return o + 2
            }
            if v3 >= 64 { return -1 }
            dst[o] = (v0 &<< 2) | (v1 &>> 4)
            dst[o + 1] = (v1 &<< 4) | (v2 &>> 2)
            dst[o + 2] = (v2 &<< 6) | v3
            return o + 3
        }
        guard written >= 0 else { return nil }
        if written < out.count { out.count = written }
        return out
    }

    private static let base32Alphabet: [UInt8] = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    /// RFC 4648 lowercase unpadded base32 directly into an uninitialized UTF-8 String.
    func encodeBase32Lower(_ bytes: UnsafeRawBufferPointer, withAccountPrefix: Bool = false) -> String {
        let prefixLen = withAccountPrefix ? 5 : 0
        let count = bytes.count
        let outLen = prefixLen + (count == 0 ? 0 : (count * 8 + 4) / 5)
        let alphabet = Self.base32Alphabet
        return String(unsafeUninitializedCapacity: outLen) { out in
            var dst = 0
            if withAccountPrefix {
                out[0] = 0x61; out[1] = 0x63; out[2] = 0x63; out[3] = 0x74; out[4] = 0x5F
                dst = 5
            }
            var buffer: UInt32 = 0
            var bits = 0
            for i in 0..<count {
                buffer = (buffer &<< 8) | UInt32(bytes[i])
                bits += 8
                while bits >= 5 {
                    out[dst] = alphabet[Int((buffer &>> UInt32(bits - 5)) & 31)]
                    dst += 1
                    bits -= 5
                }
            }
            if bits > 0 {
                out[dst] = alphabet[Int((buffer &<< UInt32(5 - bits)) & 31)]
                dst += 1
            }
            return dst
        }
    }
}
