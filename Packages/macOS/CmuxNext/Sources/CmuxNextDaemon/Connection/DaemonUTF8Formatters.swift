import Darwin
import Foundation

/// Zero-allocation UTF-8 validators, stack-buffer formatters, and line splitters for `CmuxNextDaemon`.
nonisolated struct DaemonUTF8Formatters {
    init() {}

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Zero-allocation `SlowRequestLog.isPublicID(_:)`: `<1..24 [a-z_]>_<32 [0-9a-f]>`.
    static func isPublicID(_ text: String) -> Bool {
        var copy = text
        return copy.withUTF8 { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return isPublicIDBytes(base, 0..<buf.count)
        }
    }

    static func isPublicIDBytes(_ base: UnsafePointer<UInt8>, _ range: Range<Int>) -> Bool {
        let count = range.count
        guard count >= 34 && count <= 57 else { return false }
        let start = base.advanced(by: range.lowerBound)
        let underscoreIdx = count - 33
        guard start.advanced(by: underscoreIdx).pointee == 0x5F else { return false }
        var i = 0
        while i < underscoreIdx {
            let b = start.advanced(by: i).pointee
            guard (b >= 0x61 && b <= 0x7A) || b == 0x5F else { return false }
            i += 1
        }
        i = underscoreIdx + 1
        while i < count {
            let b = start.advanced(by: i).pointee
            guard (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) else { return false }
            i += 1
        }
        return true
    }

    /// Stack-buffer ISO-8601 UTC timestamp (`YYYY-MM-DDTHH:MM:SS.mmmZ`) replacing Foundation `String(format:)`.
    static func timestamp(milliseconds: UInt64) -> String {
        var seconds = time_t(clamping: milliseconds / 1000)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        let year = Int(truncatingIfNeeded: parts.tm_year) + 1900
        let month = Int(truncatingIfNeeded: parts.tm_mon) + 1
        let day = Int(truncatingIfNeeded: parts.tm_mday)
        let hour = Int(truncatingIfNeeded: parts.tm_hour)
        let minute = Int(truncatingIfNeeded: parts.tm_min)
        let second = Int(truncatingIfNeeded: parts.tm_sec)
        let ms = Int(truncatingIfNeeded: milliseconds % 1000)
        guard year >= 0 && year <= 9999 && month >= 1 && month <= 12 && day >= 1 && day <= 31
            && hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59 && second >= 0 && second <= 60 else {
            return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", year, month, day, hour, minute, second,
                          Int32(truncatingIfNeeded: ms))
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 24) { buf in
            guard let ptr = buf.baseAddress else { return "" }
            @inline(__always)
            func digit(_ v: Int) -> UInt8 { UInt8(truncatingIfNeeded: 0x30 + v) }
            ptr.advanced(by: 0).pointee = digit(year / 1000)
            ptr.advanced(by: 1).pointee = digit((year / 100) % 10)
            ptr.advanced(by: 2).pointee = digit((year / 10) % 10)
            ptr.advanced(by: 3).pointee = digit(year % 10)
            ptr.advanced(by: 4).pointee = UInt8(ascii: "-")
            ptr.advanced(by: 5).pointee = digit(month / 10)
            ptr.advanced(by: 6).pointee = digit(month % 10)
            ptr.advanced(by: 7).pointee = UInt8(ascii: "-")
            ptr.advanced(by: 8).pointee = digit(day / 10)
            ptr.advanced(by: 9).pointee = digit(day % 10)
            ptr.advanced(by: 10).pointee = UInt8(ascii: "T")
            ptr.advanced(by: 11).pointee = digit(hour / 10)
            ptr.advanced(by: 12).pointee = digit(hour % 10)
            ptr.advanced(by: 13).pointee = UInt8(ascii: ":")
            ptr.advanced(by: 14).pointee = digit(minute / 10)
            ptr.advanced(by: 15).pointee = digit(minute % 10)
            ptr.advanced(by: 16).pointee = UInt8(ascii: ":")
            ptr.advanced(by: 17).pointee = digit(second / 10)
            ptr.advanced(by: 18).pointee = digit(second % 10)
            ptr.advanced(by: 19).pointee = UInt8(ascii: ".")
            ptr.advanced(by: 20).pointee = digit(ms / 100)
            ptr.advanced(by: 21).pointee = digit((ms / 10) % 10)
            ptr.advanced(by: 22).pointee = digit(ms % 10)
            ptr.advanced(by: 23).pointee = UInt8(ascii: "Z")
            return String(decoding: buf, as: UTF8.self)
        }
    }

    /// Formats a UUID directly to lowercase canonical 36-char string without `uuidString.lowercased()`.
    static func uuidLowercase(_ uuid: UUID) -> String {
        var bytes = uuid.uuid
        return withUnsafeBytes(of: &bytes) { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return uuid.uuidString.lowercased() }
            return hexDigits.withUnsafeBufferPointer { hexBuf in
                guard let hex = hexBuf.baseAddress else { return uuid.uuidString.lowercased() }
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 36) { dstBuf in
                    guard let dst = dstBuf.baseAddress else { return uuid.uuidString.lowercased() }
                    var out = 0
                    for i in 0..<16 {
                        if i == 4 || i == 6 || i == 8 || i == 10 {
                            dst.advanced(by: out).pointee = UInt8(ascii: "-")
                            out += 1
                        }
                        let b = src.advanced(by: i).pointee
                        dst.advanced(by: out).pointee = hex.advanced(by: Int(truncatingIfNeeded: b >> 4)).pointee
                        dst.advanced(by: out + 1).pointee = hex.advanced(by: Int(truncatingIfNeeded: b & 0x0F)).pointee
                        out += 2
                    }
                    return String(decoding: dstBuf, as: UTF8.self)
                }
            }
        }
    }

    /// Formats a UUID directly to lowercase 32-char hex (with optional ASCII prefix) without `replacingOccurrences`.
    static func uuidCompactHex(_ uuid: UUID, prefix: StaticString = "") -> String {
        var bytes = uuid.uuid
        let prefixLen = prefix.utf8CodeUnitCount
        return withUnsafeBytes(of: &bytes) { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                let p = String(decoding: UnsafeBufferPointer(start: prefix.utf8Start, count: prefixLen), as: UTF8.self)
                return p + uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            }
            return hexDigits.withUnsafeBufferPointer { hexBuf in
                guard let hex = hexBuf.baseAddress else { return uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: prefixLen + 32) { dstBuf in
                    guard let dst = dstBuf.baseAddress else { return "" }
                    if prefixLen > 0 { memcpy(dst, prefix.utf8Start, prefixLen) }
                    var out = prefixLen
                    for i in 0..<16 {
                        let b = src.advanced(by: i).pointee
                        dst.advanced(by: out).pointee = hex.advanced(by: Int(truncatingIfNeeded: b >> 4)).pointee
                        dst.advanced(by: out + 1).pointee = hex.advanced(by: Int(truncatingIfNeeded: b & 0x0F)).pointee
                        out += 2
                    }
                    return String(decoding: dstBuf, as: UTF8.self)
                }
            }
        }
    }

    /// Zero-allocation UTF-8 bare-shell matcher for `TerminalTitle.isBareShell(_:)`.
    static func isBareShell(_ title: String) -> Bool {
        var copy = title
        return copy.withUTF8 { buf -> Bool in
            guard let base = buf.baseAddress, buf.count > 0 else { return false }
            var start = 0
            if base.pointee == UInt8(ascii: "-") { start = 1 }
            let len = buf.count - start
            @inline(__always)
            func eq(_ literal: StaticString) -> Bool {
                guard len == literal.utf8CodeUnitCount else { return false }
                return memcmp(base.advanced(by: start), literal.utf8Start, len) == 0
            }
            switch len {
            case 1: return base.advanced(by: start).pointee == UInt8(ascii: "~")
            case 2: return eq("sh") || eq("nu")
            case 3: return eq("zsh") || eq("ksh")
            case 4: return eq("bash") || eq("fish") || eq("dash") || eq("tcsh") || eq("pwsh")
            case 5: return eq("login")
            default: return false
            }
        }
    }

    /// Pure-Swift UTF-8 newline split matching `text.components(separatedBy: "\n")` without `NSString` bridging.
    static func splitNewlines(_ text: String) -> [String] {
        var copy = text
        return copy.withUTF8 { buf -> [String] in
            guard let base = buf.baseAddress else { return [""] }
            let count = buf.count
            var lines: [String] = []
            lines.reserveCapacity(32)
            var start = 0
            while start <= count {
                let remaining = count - start
                if remaining == 0 {
                    lines.append("")
                    break
                }
                guard let hit = memchr(base.advanced(by: start), 0x0A, remaining) else {
                    lines.append(String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: remaining), as: UTF8.self))
                    break
                }
                let found = UnsafePointer<UInt8>(hit.assumingMemoryBound(to: UInt8.self)) - base
                lines.append(String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: found - start), as: UTF8.self))
                start = found + 1
            }
            return lines
        }
    }
}
