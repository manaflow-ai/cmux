import Foundation

/// Constructable UTF-8 line and horizontal-whitespace scanner shared by `MiniTOMLScanner`,
/// AWS INI profile parsing, and Codex keyring configuration detection.
struct ConfigLineScanner: Sendable {
    private let utf8 = CodeRouterUTF8Scanner()

    init() {}

    /// Scans to the next `Character.isNewline` byte sequence: `\n`, `\r`, `\r\n`,
    /// `\u{000B}`, `\u{000C}`, `\u{0085}` (`C2 85`), `\u{2028}` (`E2 80 A8`), `\u{2029}` (`E2 80 A9`).
    @inline(__always)
    func scanLineEnd(_ buf: UnsafeBufferPointer<UInt8>, from start: Int, count: Int) -> (lineEnd: Int, nextPos: Int) {
        var i = start
        while i < count {
            let b = buf[i]
            if b <= 0x0D {
                if b >= 0x0A {
                    if b == 0x0D, i + 1 < count, buf[i + 1] == 0x0A { return (i, i + 2) }
                    return (i, i + 1)
                }
            } else if b == 0xC2, i + 1 < count, buf[i + 1] == 0x85 {
                return (i, i + 2)
            } else if b == 0xE2, i + 2 < count, buf[i + 1] == 0x80, (buf[i + 2] == 0xA8 || buf[i + 2] == 0xA9) {
                return (i, i + 3)
            }
            i += 1
        }
        return (count, count)
    }

    /// Trims horizontal whitespace matching `CharacterSet.whitespaces` (`0x20`/`0x09` in ASCII;
    /// rare non-ASCII boundary whitespace shrinks via UTF-8 scalar count).
    @inline(__always)
    func trimHorizontalWhitespace(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (Int, Int) {
        var s = start, e = end
        while s < e, buf[s] == 0x20 || buf[s] == 0x09 { s += 1 }
        while e > s, buf[e - 1] == 0x20 || buf[e - 1] == 0x09 { e -= 1 }
        if s < e, (buf[s] >= 0x80 || buf[e - 1] >= 0x80) {
            return trimUnicodeHorizontalWhitespace(buf, start: s, end: e)
        }
        return (s, e)
    }

    private func trimUnicodeHorizontalWhitespace(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (Int, Int) {
        let slice = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        let trimmed = slice.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return (start, start) }
        if trimmed.utf8.count == end - start { return (start, end) }
        var lead = 0
        for scalar in slice.unicodeScalars {
            if CharacterSet.whitespaces.contains(scalar) { lead += scalar.utf8.count } else { break }
        }
        var trail = 0
        for scalar in slice.unicodeScalars.reversed() {
            if CharacterSet.whitespaces.contains(scalar) { trail += scalar.utf8.count } else { break }
        }
        let ns = start + lead
        return (ns, max(ns, end - trail))
    }

    @inline(__always)
    func decodeSlice(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String {
        String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
    }

    @inline(__always)
    func hasPrefix(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ prefix: [UInt8]) -> Bool {
        guard end - start >= prefix.count else { return false }
        for i in 0..<prefix.count where buf[start + i] != prefix[i] { return false }
        return true
    }

    @inline(__always)
    func equalsBytes(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ target: [UInt8]) -> Bool {
        guard end - start == target.count else { return false }
        for i in 0..<target.count where buf[start + i] != target[i] { return false }
        return true
    }

    /// `[default]`, `[profile work]` and `[work]` section names; `[sso-session …]` is not a profile.
    func parseINIProfiles(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var result: [String] = []
        utf8.withUTF8Bytes(text) { buf in
            let count = buf.count
            var pos = 0
            while pos < count {
                let lineStart = pos
                let (lineEnd, nextPos) = scanLineEnd(buf, from: pos, count: count)
                pos = nextPos
                guard lineStart < lineEnd else { continue }
                let (s, e) = trimHorizontalWhitespace(buf, start: lineStart, end: lineEnd)
                guard e - s >= 2, buf[s] == 0x5B, buf[e - 1] == 0x5D else { continue }
                let (ns, ne) = trimHorizontalWhitespace(buf, start: s + 1, end: e - 1)
                guard ns < ne else { continue }
                if hasPrefix(buf, start: ns, end: ne, Self.ssoSessionPrefix)
                    || hasPrefix(buf, start: ns, end: ne, Self.servicesPrefix) { continue }
                if hasPrefix(buf, start: ns, end: ne, Self.profilePrefix) {
                    let (ps, pe) = trimHorizontalWhitespace(buf, start: ns + 8, end: ne)
                    if ps < pe { result.append(decodeSlice(buf, start: ps, end: pe)) }
                } else {
                    result.append(decodeSlice(buf, start: ns, end: ne))
                }
            }
        }
        return result
    }

    /// Detects `cli_auth_credentials_store = "keyring" | "auto"` in Codex's `config.toml`.
    func codexUsesKeyring(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return utf8.withUTF8Bytes(text) { buf in
            let count = buf.count
            var pos = 0
            while pos < count {
                let lineStart = pos
                let (lineEnd, nextPos) = scanLineEnd(buf, from: pos, count: count)
                pos = nextPos
                guard lineStart < lineEnd else { continue }
                var kStart = lineStart
                while kStart < lineEnd, buf[kStart] == 0x3D { kStart += 1 }
                var eqPos = kStart
                while eqPos < lineEnd, buf[eqPos] != 0x3D { eqPos += 1 }
                guard eqPos < lineEnd else { continue }
                let vStart = eqPos + 1
                guard vStart < lineEnd else { continue }
                let (ks, ke) = trimHorizontalWhitespace(buf, start: kStart, end: eqPos)
                guard equalsBytes(buf, start: ks, end: ke, Self.keyringKey) else { continue }
                let (vs, ve) = trimHorizontalWhitespace(buf, start: vStart, end: lineEnd)
                var qs = vs, qe = ve
                while qs < qe, buf[qs] == 0x22 || buf[qs] == 0x27 { qs += 1 }
                while qe > qs, buf[qe - 1] == 0x22 || buf[qe - 1] == 0x27 { qe -= 1 }
                if equalsBytes(buf, start: qs, end: qe, Self.keyringValue)
                    || equalsBytes(buf, start: qs, end: qe, Self.autoValue) { return true }
            }
            return false
        }
    }

    private static let ssoSessionPrefix: [UInt8] = Array("sso-session".utf8)
    private static let servicesPrefix: [UInt8] = Array("services".utf8)
    private static let profilePrefix: [UInt8] = Array("profile ".utf8)
    private static let keyringKey: [UInt8] = Array("cli_auth_credentials_store".utf8)
    private static let keyringValue: [UInt8] = Array("keyring".utf8)
    private static let autoValue: [UInt8] = Array("auto".utf8)
}
