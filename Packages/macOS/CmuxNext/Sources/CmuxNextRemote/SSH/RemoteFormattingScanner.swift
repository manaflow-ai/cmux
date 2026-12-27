import CryptoKit
import Foundation

/// Constructable UTF-8 fast-path formatter for shell quoting, DNS label derivation,
/// remote command assembly, and streaming SHA-256 hashing.
struct RemoteFormattingScanner: Sendable {
    static let shared = RemoteFormattingScanner()

    init() {}

    func quoteShellWord(_ text: String) -> String {
        quoteUTF8(text.utf8, prefix: nil)
    }

    func shellWord(_ path: String) -> String {
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") {
            let start = path.utf8.index(path.utf8.startIndex, offsetBy: 2)
            return quoteUTF8(path.utf8[start...], prefix: "\"$HOME\"/")
        }
        return quoteUTF8(path.utf8, prefix: nil)
    }

    private func quoteUTF8<C: Collection>(_ bytes: C, prefix: StaticString?) -> String where C.Element == UInt8 {
        var quotes = 0
        for b in bytes where b == 0x27 { quotes += 1 }
        let prefixLen = prefix?.utf8CodeUnitCount ?? 0
        let total = prefixLen + bytes.count + 2 + quotes * 3
        return String(unsafeUninitializedCapacity: total) { dst in
            var pos = 0
            if let prefix {
                let pBase = prefix.utf8Start
                for i in 0..<prefixLen {
                    dst[pos] = pBase[i]
                    pos += 1
                }
            }
            dst[pos] = 0x27
            pos += 1
            if quotes == 0 {
                for b in bytes {
                    dst[pos] = b
                    pos += 1
                }
            } else {
                for b in bytes {
                    if b == 0x27 {
                        dst[pos] = 0x27
                        dst[pos + 1] = 0x5C
                        dst[pos + 2] = 0x27
                        dst[pos + 3] = 0x27
                        pos += 4
                    } else {
                        dst[pos] = b
                        pos += 1
                    }
                }
            }
            dst[pos] = 0x27
            pos += 1
            return pos
        }
    }

    func dnsLabel(_ name: String) -> String? {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: String?? = name.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            let count = buf.count
            if count <= 128 {
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { out in
                    var len = 0
                    for i in 0..<count {
                        let b = buf[i]
                        if b >= 0x80 { return nil }
                        let low = utf8Scanner.asciiLower(b)
                        if utf8Scanner.isASCIIAlnum(low) || low == 0x2E || low == 0x2D {
                            out[len] = low
                            len += 1
                        } else if low == 0x20 || low == 0x5F {
                            if len == 0 || out[len - 1] != 0x2D {
                                out[len] = 0x2D
                                len += 1
                            }
                        }
                    }
                    var lo = 0
                    var hi = len
                    while lo < hi && (out[lo] == 0x2D || out[lo] == 0x2E) { lo += 1 }
                    while hi > lo && (out[hi - 1] == 0x2D || out[hi - 1] == 0x2E) { hi -= 1 }
                    if lo >= hi { return Optional<String?>.some(nil) }
                    return Optional<String?>.some(String(decoding: out[lo..<hi], as: UTF8.self))
                }
            }
            var out: [UInt8] = []
            out.reserveCapacity(count)
            for b in buf {
                if b >= 0x80 { return nil }
                let low = utf8Scanner.asciiLower(b)
                if utf8Scanner.isASCIIAlnum(low) || low == 0x2E || low == 0x2D {
                    out.append(low)
                } else if low == 0x20 || low == 0x5F {
                    if out.last != 0x2D { out.append(0x2D) }
                }
            }
            var lo = 0
            var hi = out.count
            while lo < hi && (out[lo] == 0x2D || out[lo] == 0x2E) { lo += 1 }
            while hi > lo && (out[hi - 1] == 0x2D || out[hi - 1] == 0x2E) { hi -= 1 }
            return lo < hi ? Optional<String?>.some(String(decoding: out[lo..<hi], as: UTF8.self)) : Optional<String?>.some(nil)
        }.flatMap { $0 }
        if let result = fast { return result }
        var out: [UInt8] = []
        out.reserveCapacity(name.utf8.count)
        for scalar in name.lowercased().unicodeScalars where scalar.isASCII {
            let b = UInt8(scalar.value)
            if utf8Scanner.isASCIIAlnum(b) || b == 0x2E || b == 0x2D {
                out.append(b)
            } else if b == 0x20 || b == 0x5F {
                if out.last != 0x2D { out.append(0x2D) }
            }
        }
        var lo = 0
        var hi = out.count
        while lo < hi && (out[lo] == 0x2D || out[lo] == 0x2E) { lo += 1 }
        while hi > lo && (out[hi - 1] == 0x2D || out[hi - 1] == 0x2E) { hi -= 1 }
        return lo < hi ? String(decoding: out[lo..<hi], as: UTF8.self) : nil
    }

    func formatRemoteCommand(_ argv: [String]) -> String? {
        guard !argv.isEmpty else { return nil }
        let utf8Scanner = RemoteUTF8Scanner.shared
        var total = 0
        for (idx, word) in argv.enumerated() {
            guard utf8Scanner.isSecretCommandWord(word) else { return nil }
            total += word.utf8.count + (idx == 0 ? 0 : 3)
        }
        return String(unsafeUninitializedCapacity: total) { dst in
            var pos = 0
            for (idx, word) in argv.enumerated() {
                if idx > 0 {
                    dst[pos] = 0x20
                    dst[pos + 1] = 0x22
                    pos += 2
                }
                for b in word.utf8 {
                    dst[pos] = b
                    pos += 1
                }
                if idx > 0 {
                    dst[pos] = 0x22
                    pos += 1
                }
            }
            return pos
        }
    }

    func hashUTF8(_ text: String, into hasher: inout SHA256) {
        let updated = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return true
        }
        if updated != true {
            var copy = text
            copy.withUTF8 { buf in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            }
        }
    }

    func hashLowercasedUTF8(_ text: String, into hasher: inout SHA256) {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let done = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            for b in buf where b >= 0x80 { return false }
            let count = buf.count
            if count <= 128 {
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { tmp in
                    for i in 0..<count { tmp[i] = utf8Scanner.asciiLower(buf[i]) }
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(tmp))
                }
            } else {
                var lowered = [UInt8](repeating: 0, count: count)
                for i in 0..<count { lowered[i] = utf8Scanner.asciiLower(buf[i]) }
                lowered.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            }
            return true
        }
        if done != true {
            hashUTF8(text.lowercased(), into: &hasher)
        }
    }

    @inline(__always)
    func hashStatic(_ text: StaticString, into hasher: inout SHA256) {
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
    }

    @inline(__always)
    func hashByte(_ byte: UInt8, into hasher: inout SHA256) {
        withUnsafeBytes(of: byte) { hasher.update(bufferPointer: $0) }
    }

    func hashInt(_ value: Int, into hasher: inout SHA256) {
        if value == 0 {
            hashByte(0x30, into: &hasher)
            return
        }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 24) { buf in
            let neg = value < 0
            var u: UInt = neg ? UInt(bitPattern: 0 &- value) : UInt(bitPattern: value)
            var pos = 24
            while u > 0 { pos -= 1; buf[pos] = 0x30 &+ UInt8(u % 10); u /= 10 }
            if neg { pos -= 1; buf[pos] = 0x2D }
            if let rawBase = buf.baseAddress { hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBase + pos, count: 24 - pos)) }
        }
    }

    func appendPathComponent(_ base: String, _ component: String) -> String {
        if base.isEmpty { return component }
        if base.utf8.last == 0x2F { return base + component }
        return base + "/" + component
    }
}
