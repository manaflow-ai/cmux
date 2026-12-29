import Foundation

nonisolated extension ExternalOpenRouter {
    @inline(__always)
    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    static func isSharePagePath(_ path: String) -> Bool {
        var copy = path
        return copy.withUTF8 { buf in
            let count = buf.count
            guard count >= 19, buf[0] == 0x2F, (buf[1] == 0x67 || buf[1] == 0x69), buf[2] == 0x2F else { return false }
            let end = (buf[count - 1] == 0x2F) ? (count - 1) : count
            let idLen = end - 3
            guard idLen >= 16 && idLen <= 128 else { return false }
            for i in 3..<end {
                let b = buf[i]
                if !(isASCIIAlnum(b) || b == 0x2D || b == 0x5F) { return false }
            }
            return true
        }
    }

    /// ASCII only: a look-alike letter (Cyrillic `а`, the Kelvin sign) would name another host
    /// than the one the confirmation seems to show.
    static func isHostName(_ host: String) -> Bool {
        var copy = host
        return copy.withUTF8 { buf in
            let count = buf.count
            guard count > 0, count <= 253, buf[0] != 0x2D else { return false }
            for b in buf {
                if !(isASCIIAlnum(b) || b == 0x2E || b == 0x2D || b == 0x5F || b == 0x3A || b == 0x25) { return false }
            }
            return true
        }
    }

    static func isLogin(_ user: String) -> Bool {
        var copy = user
        return copy.withUTF8 { buf in
            let count = buf.count
            guard count > 0, count <= 64, buf[0] != 0x2D else { return false }
            for b in buf {
                if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x2D) { return false }
            }
            return true
        }
    }

    static func isManToken(_ token: String) -> Bool {
        var copy = token
        let fast: Bool? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return true }
            if buf[0] == 0x2D { return false }
            for b in buf {
                if b >= 0x80 { return nil }
                if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x2B || b == 0x3A || b == 0x2D) { return false }
            }
            return count <= 128
        }
        if let fast { return fast }
        return !token.hasPrefix("-") && token.count <= 128
            && token.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._+:-".unicodeScalars.contains($0) }
    }
}

nonisolated extension SSHLinkTarget {
    public static func trustKey(_ host: String) -> String {
        var copy = host
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            var lo = 0
            while lo < count, buf[lo] == 0x20 || buf[lo] == 0x09 { lo += 1 }
            if lo == count { return "" }
            if buf[lo] >= 0x80 { return nil }
            var hi = count
            while hi > lo, buf[hi - 1] == 0x20 || buf[hi - 1] == 0x09 { hi -= 1 }
            if buf[hi - 1] >= 0x80 { return nil }
            if hi - lo >= 2, buf[lo] == 0x5B, buf[hi - 1] == 0x5D {
                lo += 1
                hi -= 1
            }
            var zoneStart = hi
            var hasUpper = false
            var i = lo
            while i < hi {
                let b = buf[i]
                if b == 0x25 { zoneStart = i; break } // '%'
                if b >= 0x41 && b <= 0x5A { hasUpper = true }
                i += 1
            }
            if !hasUpper {
                if lo == 0 && hi == count { return host }
                return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
            }
            let outLen = hi - lo
            return String(unsafeUninitializedCapacity: outLen) { dst in
                var w = 0
                var k = lo
                while k < zoneStart {
                    let b = buf[k]
                    dst[w] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    w += 1; k += 1
                }
                while k < hi {
                    dst[w] = buf[k]
                    w += 1; k += 1
                }
                return w
            }
        }
        if let fast { return fast }
        var key = host.trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("["), key.hasSuffix("]") { key = String(key.dropFirst().dropLast()) }
        let zone = key.firstIndex(of: "%").map { String(key[$0...]) } ?? ""
        let address = String(key.dropLast(zone.count))
        return String(decoding: address.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self) + zone
    }
}
