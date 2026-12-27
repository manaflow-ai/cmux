import Foundation

/// Constructable UTF-8 fast-path scanner for `CmuxNextCodeRouter` string trimming,
/// credential validation, handle checks, endpoint matching, and path-segment escaping.
struct CodeRouterUTF8Scanner: Sendable {
    init() {}

    @inline(__always)
    func withUTF8Bytes<R>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = text.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        let copy = Array(text.utf8)
        return copy.withUnsafeBufferPointer(body)
    }

    @inline(__always)
    func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    /// Trims leading and trailing whitespace and newlines with zero allocation
    /// when an ASCII string is already trimmed. Falls back to Foundation for
    /// non-ASCII boundary bytes to preserve exact `CharacterSet.whitespacesAndNewlines` parity.
    func trimWhitespaceAndNewlines(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        enum Action { case unchanged, empty, slice(Int, Int), fallback }
        let action: Action = withUTF8Bytes(text) { buf in
            let count = buf.count
            guard count > 0 else { return .empty }
            let first = buf[0], last = buf[count - 1]
            if first < 0x80, !isASCIIWhitespace(first), last < 0x80, !isASCIIWhitespace(last) {
                return .unchanged
            }
            var start = 0
            while start < count, buf[start] < 0x80, isASCIIWhitespace(buf[start]) { start += 1 }
            if start == count { return .empty }
            var end = count
            while end > start, buf[end - 1] < 0x80, isASCIIWhitespace(buf[end - 1]) { end -= 1 }
            if buf[start] >= 0x80 || buf[end - 1] >= 0x80 { return .fallback }
            return (start == 0 && end == count) ? .unchanged : .slice(start, end)
        }
        switch action {
        case .unchanged: return text
        case .empty: return ""
        case .slice(let start, let end):
            return withUTF8Bytes(text) { buf in
                String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
            }
        case .fallback: return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @inline(__always)
    func trimmedNonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let trimmed = trimWhitespaceAndNewlines(text)
        return trimmed.isEmpty ? nil : trimmed
    }

    func hasNonWhitespace(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let result: Int = withUTF8Bytes(text) { buf in
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return -1 }
                if !isASCIIWhitespace(b) { return 1 }
            }
            return 0
        }
        if result >= 0 { return result == 1 }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Claude Code truthy switch check: on unless empty, `"0"`, or case-insensitive `"false"`.
    func isTruthySwitch(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let fast: Int = withUTF8Bytes(value) { buf in
            let count = buf.count
            var start = 0
            while start < count, buf[start] < 0x80, isASCIIWhitespace(buf[start]) { start += 1 }
            if start == count { return 0 }
            var end = count
            while end > start, buf[end - 1] < 0x80, isASCIIWhitespace(buf[end - 1]) { end -= 1 }
            if buf[start] >= 0x80 || buf[end - 1] >= 0x80 { return -1 }
            let len = end - start
            if len == 1, buf[start] == 0x30 { return 0 }
            if len == 5,
               (buf[start] | 0x20) == 0x66, (buf[start + 1] | 0x20) == 0x61,
               (buf[start + 2] | 0x20) == 0x6C, (buf[start + 3] | 0x20) == 0x73,
               (buf[start + 4] | 0x20) == 0x65 { return 0 }
            return 1
        }
        if fast >= 0 { return fast == 1 }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed != "0" && trimmed.lowercased() != "false"
    }

    /// Escapes `%` as `%25` and `:` as `%3A` in one pass with zero allocation when clean.
    func escapeCodexIdentityField(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        let extra: Int = withUTF8Bytes(value) { buf in
            var count = 0
            for i in 0..<buf.count {
                let b = buf[i]
                if b == 0x25 || b == 0x3A { count += 1 }
            }
            return count
        }
        guard extra > 0 else { return value }
        return withUTF8Bytes(value) { buf in
            String(unsafeUninitializedCapacity: buf.count + extra * 2) { out in
                var dst = 0
                for i in 0..<buf.count {
                    let b = buf[i]
                    if b == 0x25 {
                        out[dst] = 0x25; out[dst + 1] = 0x32; out[dst + 2] = 0x35; dst += 3
                    } else if b == 0x3A {
                        out[dst] = 0x25; out[dst + 1] = 0x33; out[dst + 2] = 0x41; dst += 3
                    } else {
                        out[dst] = b; dst += 1
                    }
                }
                return dst
            }
        }
    }

    /// Strips every whitespace and invisible zero-width/BOM scalar from a pasted secret.
    func stripCredentialWhitespace(_ secret: String) -> String {
        guard !secret.isEmpty else { return secret }
        let scan: (nonASCII: Bool, wsCount: Int) = withUTF8Bytes(secret) { buf in
            var ws = 0
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return (true, ws) }
                if isASCIIWhitespace(b) { ws += 1 }
            }
            return (false, ws)
        }
        if !scan.nonASCII {
            guard scan.wsCount > 0 else { return secret }
            return withUTF8Bytes(secret) { buf in
                String(unsafeUninitializedCapacity: buf.count - scan.wsCount) { out in
                    var dst = 0
                    for i in 0..<buf.count {
                        let b = buf[i]
                        if !isASCIIWhitespace(b) { out[dst] = b; dst += 1 }
                    }
                    return dst
                }
            }
        }
        var needsStrip = false
        for scalar in secret.unicodeScalars where isInvisibleOrWhitespace(scalar) {
            needsStrip = true; break
        }
        guard needsStrip else { return secret }
        var view = String.UnicodeScalarView()
        view.reserveCapacity(secret.unicodeScalars.count)
        for scalar in secret.unicodeScalars where !isInvisibleOrWhitespace(scalar) {
            view.append(scalar)
        }
        return String(view)
    }

    @inline(__always)
    private func isInvisibleOrWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return true }
        switch scalar.value {
        case 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF: return true
        default: return false
        }
    }

    /// One printable ASCII token of length 16...4096 in a single UTF-8 pass.
    func looksLikeAPIKey(_ value: String) -> Bool {
        let count = value.utf8.count
        guard count >= 16, count <= 4096 else { return false }
        return withUTF8Bytes(value) { buf in
            for i in 0..<buf.count {
                let b = buf[i]
                if b <= 0x20 || b >= 0x7F { return false }
            }
            return true
        }
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return allowed
    }()

    private static let pathAllowedMasks: (lo: UInt64, hi: UInt64) = {
        var lo: UInt64 = 0, hi: UInt64 = 0
        for byte in UInt8(0)..<128 {
            if let scalar = UnicodeScalar(Int(byte)), pathSegmentAllowed.contains(scalar) {
                if byte < 64 { lo |= (1 &<< UInt64(byte)) } else { hi |= (1 &<< UInt64(byte - 64)) }
            }
        }
        return (lo, hi)
    }()

    func encodePathSegment(_ value: String) -> String? {
        guard !value.isEmpty, value != ".", value != ".." else { return nil }
        let masks = Self.pathAllowedMasks
        let allSafeASCII: Bool = withUTF8Bytes(value) { buf in
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return false }
                let allowed = b < 64
                    ? ((masks.lo & (1 &<< UInt64(b))) != 0)
                    : ((masks.hi & (1 &<< UInt64(b - 64))) != 0)
                if !allowed { return false }
            }
            return true
        }
        if allSafeASCII { return value }
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed),
              !encoded.isEmpty, encoded != ".", encoded != ".." else { return nil }
        return encoded
    }

    /// `acct_` followed by one or more lowercase RFC 4648 base32 bytes.
    func isValidAccountHandle(_ handle: String) -> Bool {
        guard handle.utf8.count > 5 else { return false }
        return withUTF8Bytes(handle) { buf in
            guard buf[0] == 0x61, buf[1] == 0x63, buf[2] == 0x63, buf[3] == 0x74, buf[4] == 0x5F else { return false }
            for i in 5..<buf.count {
                let b = buf[i]
                if !((b >= 0x61 && b <= 0x7A) || (b >= 0x32 && b <= 0x37)) { return false }
            }
            return true
        }
    }

    private static let accountsPrefix: [UInt8] = Array("/api/coderouter/accounts".utf8)
    private static let claudeUpstreamPrefix: [UInt8] = Array("/api/coderouter/claude-upstream".utf8)

    /// Matches `/api/coderouter/accounts*` and `/api/coderouter/claude-upstream*`
    /// with exact parity to `split(separator: "?", maxSplits: 1)` + prefix check.
    func isAccountEndpointPath(_ path: String) -> Bool {
        let fast: Int = withUTF8Bytes(path) { buf in
            let count = buf.count
            var start = 0
            while start < count, buf[start] == 0x3F {
                if start + 1 < count, buf[start + 1] >= 0x80 { return -1 }
                start += 1
            }
            let a = matchEndpoint(buf, start: start, count: count, prefix: Self.accountsPrefix)
            if a != 0 { return a }
            return matchEndpoint(buf, start: start, count: count, prefix: Self.claudeUpstreamPrefix)
        }
        if fast >= 0 { return fast == 1 }
        let trimmed = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return ["/api/coderouter/accounts", "/api/coderouter/claude-upstream"].contains { trimmed == $0 || trimmed.hasPrefix($0 + "/") }
    }

    @inline(__always)
    private func matchEndpoint(_ buf: UnsafeBufferPointer<UInt8>, start: Int, count: Int, prefix: [UInt8]) -> Int {
        let end = start + prefix.count
        guard end <= count else { return 0 }
        for i in 0..<prefix.count where buf[start + i] != prefix[i] { return 0 }
        if end == count { return 1 }
        let next = buf[end]
        if next == 0x2F { return 1 }
        if next == 0x3F {
            return (end + 1 >= count || buf[end + 1] < 0x80) ? 1 : -1
        }
        return 0
    }
}
