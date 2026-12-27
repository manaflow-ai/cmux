import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-regex pure-ASCII fast path for `ErrorRedactor.redact(_:)`.
/// Produces bit-for-bit identical output to the `NSRegularExpression` pipeline on every ASCII input.
package struct ErrorRedactorFastPath {
    package init() {}
    static let redactedBytes: [UInt8] = Array("<redacted>".utf8)
    static let bearerRedactedBytes: [UInt8] = Array("Bearer <redacted>".utf8)
    static let jwtBytes: [UInt8] = Array("<jwt>".utf8)
    static let blobBytes: [UInt8] = Array("<blob>".utf8)

    struct TriggerFlags: OptionSet {
        let rawValue: UInt8
        static let hasAt = TriggerFlags(rawValue: 1 << 0)
        static let hasColon = TriggerFlags(rawValue: 1 << 1)
        static let hasEquals = TriggerFlags(rawValue: 1 << 2)
        static let hasBearer = TriggerFlags(rawValue: 1 << 3)
        static let hasEyJ = TriggerFlags(rawValue: 1 << 4)
        static let hasTokenPrefix = TriggerFlags(rawValue: 1 << 5)
        static let hasBlob = TriggerFlags(rawValue: 1 << 6)
    }

    /// SWAR 8-byte check for pure ASCII (`byte < 0x80`).
    package static func isASCII(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buffer.count
        guard let base = buffer.baseAddress, count > 0 else { return true }
        var i = 0
        var acc: UInt64 = 0
        while i + 8 <= count {
            var word: UInt64 = 0
            memcpy(&word, base.advanced(by: i), 8)
            acc |= word
            i += 8
        }
        if (acc & 0x8080_8080_8080_8080) != 0 { return false }
        while i < count {
            if base[i] >= 0x80 { return false }
            i += 1
        }
        return true
    }

    /// Redacts a pure-ASCII string without regex or NSString bridging.
    /// Returns `nil` only if percent-decoding a query key produces non-ASCII bytes (caller falls back).
    static func redactASCII(_ text: String, bytes: UnsafeBufferPointer<UInt8>) -> String? {
        if bytes.count == 0 { return text }
        let flags = scanTriggers(bytes)
        if flags.isEmpty { return text }

        var src = Array(bytes)
        var dst: [UInt8] = []
        var anyChanged = false

        if flags.contains(.hasAt) && flags.contains(.hasColon), passURLCredentials(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if (flags.contains(.hasColon) || flags.contains(.hasEquals)), passAuthCookieHeaders(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if flags.contains(.hasBearer), passBearer(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if flags.contains(.hasEyJ), passJWT(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if flags.contains(.hasTokenPrefix), passAPIKeys(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if flags.contains(.hasBlob), passLongBlobs(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if (flags.contains(.hasColon) || flags.contains(.hasEquals)),
           ErrorRedactorAssignmentsFastPath.redactAssignments(in: src, into: &dst) {
            swap(&src, &dst)
            anyChanged = true
        }
        if flags.contains(.hasEquals) {
            guard let queryChanged = ErrorRedactorAssignmentsFastPath.redactQueryAssignments(in: src, into: &dst) else {
                return nil
            }
            if queryChanged {
                swap(&src, &dst)
                anyChanged = true
            }
        }

        return anyChanged ? String(decoding: src, as: UTF8.self) : text
    }

    private static func scanTriggers(_ bytes: UnsafeBufferPointer<UInt8>) -> TriggerFlags {
        let count = bytes.count
        guard let base = bytes.baseAddress else { return [] }
        var flags: TriggerFlags = []
        var blobRun = 0
        var prevWord = false
        var i = 0

        while i < count {
            let b = base[i]
            if isBlobChar(b) {
                blobRun += 1
                if blobRun == 48 { flags.insert(.hasBlob) }
            } else {
                blobRun = 0
            }
            if b == 0x40 { flags.insert(.hasAt) }
            else if b == 0x3A { flags.insert(.hasColon) }
            else if b == 0x3D { flags.insert(.hasEquals) }

            let word = ErrorRedactorAssignmentsFastPath.isASCIIWord(b)
            if word && !prevWord && i + 1 < count {
                let b1 = base[i + 1]
                switch b {
                case 0x62, 0x42: if b1 == 0x65 || b1 == 0x45 { flags.insert(.hasBearer) }
                case 0x65: if b1 == 0x79, i + 2 < count, base[i + 2] == 0x4A { flags.insert(.hasEyJ) }
                case 0x73, 0x70, 0x72: if b1 == 0x6B { flags.insert(.hasTokenPrefix) }
                case 0x67: if b1 == 0x68 || b1 == 0x69 { flags.insert(.hasTokenPrefix) }
                case 0x78: if b1 == 0x6F { flags.insert(.hasTokenPrefix) }
                case 0x41: if b1 == 0x4B || b1 == 0x53 { flags.insert(.hasTokenPrefix) }
                default: break
                }
            }
            prevWord = word
            i += 1
        }
        return flags
    }

    @inline(__always) static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
    @inline(__always) static func isSchemeBody(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2E || b == 0x2D
    }
    @inline(__always) static func isURLCredStop(_ b: UInt8) -> Bool {
        b == 0x2F || b == 0x3F || b == 0x23 || ErrorRedactorAssignmentsFastPath.isASCIISpace(b)
    }
    @inline(__always) static func isTokenBodyChar(_ b: UInt8) -> Bool {
        ErrorRedactorAssignmentsFastPath.isASCIIWord(b) || b == 0x2D
    }
    @inline(__always) static func isBlobChar(_ b: UInt8) -> Bool {
        ErrorRedactorAssignmentsFastPath.isASCIIWord(b) || b == 0x2B || b == 0x2F || b == 0x3D || b == 0x2D
    }
    @inline(__always) static func isBearerTokenChar(_ b: UInt8) -> Bool {
        isBlobChar(b) || b == 0x2E || b == 0x7E
    }
    @inline(__always) static func equalsLower(_ src: [UInt8], _ i: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { buf in
            for j in 0..<buf.count {
                let c = src[i + j]
                let lo = (c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c
                if lo != buf[j] { return false }
            }
            return true
        }
    }
    @inline(__always) static func equalsExact(_ src: [UInt8], _ i: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { buf in
            for j in 0..<buf.count {
                if src[i + j] != buf[j] { return false }
            }
            return true
        }
    }
}
