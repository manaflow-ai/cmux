import CmuxNextDesignTokens
import Foundation

/// Zero-allocation UTF-8 formatters for ``WebTheme`` (`css`, `fixed3`, `appFontStack`).
/// Preserves exact byte-for-byte parity with the Foundation `String(format:)` and
/// `trimmingCharacters`/`replacingOccurrences` paths while avoiding per-call bridging and Locale churn.
nonisolated enum WebThemeFormat {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    static let paletteKeys: [String] = (0..<16).map(String.init)
    private static let systemUIStackBytes: [UInt8] = Array("\", \(WebTheme.systemUIStack)".utf8)

    /// Packed UTF-8 representations of `String(WebTheme.cssAlpha(Double(i) / 255))` for every 8-bit alpha `0...255`.
    private static let alphaTable: (bytes: [UInt8], entries: [(offset: UInt16, count: UInt8)]) = {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(1280)
        var entries: [(offset: UInt16, count: UInt8)] = []
        entries.reserveCapacity(256)
        for i in 0...255 {
            let value = ((Double(i) / 255.0 * 1000.0).rounded() / 1000.0)
            let utf8 = String(value).utf8
            let offset = UInt16(bytes.count)
            bytes.append(contentsOf: utf8)
            entries.append((offset, UInt8(utf8.count)))
        }
        return (bytes, entries)
    }()

    /// `rgba(r, g, b, a)` with 0-255 channels and 8-bit rounded alpha.
    static func css(_ color: ThemeRGB) -> String {
        let r = color.red, g = color.green, b = color.blue, a = color.alpha
        guard r >= 0, r <= 1, g >= 0, g <= 1, b >= 0, b <= 1, a >= 0, a <= 1 else {
            return "rgba(\(Int((r * 255).rounded())), \(Int((g * 255).rounded())), \(Int((b * 255).rounded())), \(WebTheme.cssAlpha(a)))"
        }
        let rByte = Int((r * 255).rounded())
        let gByte = Int((g * 255).rounded())
        let bByte = Int((b * 255).rounded())
        let aByte = Int((a * 255).rounded())
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32) { buf in
            // "rgba("
            buf[0] = 0x72; buf[1] = 0x67; buf[2] = 0x62; buf[3] = 0x61; buf[4] = 0x28
            var pos = 5
            pos = writeUInt8Decimal(rByte, into: buf, at: pos)
            buf[pos] = 0x2C; buf[pos &+ 1] = 0x20; pos &+= 2
            pos = writeUInt8Decimal(gByte, into: buf, at: pos)
            buf[pos] = 0x2C; buf[pos &+ 1] = 0x20; pos &+= 2
            pos = writeUInt8Decimal(bByte, into: buf, at: pos)
            buf[pos] = 0x2C; buf[pos &+ 1] = 0x20; pos &+= 2
            let entry = alphaTable.entries[aByte]
            let start = Int(entry.offset)
            let count = Int(entry.count)
            for i in 0..<count {
                buf[pos &+ i] = alphaTable.bytes[start &+ i]
            }
            pos &+= count
            buf[pos] = 0x29 // ')'
            pos &+= 1
            return String(decoding: UnsafeBufferPointer(start: buf.baseAddress, count: pos), as: UTF8.self)
        }
    }

    @inline(__always)
    private static func writeUInt8Decimal(_ value: Int, into buf: UnsafeMutableBufferPointer<UInt8>, at pos: Int) -> Int {
        if value >= 100 {
            let h = value / 100
            let rem = value &- h &* 100
            let t = rem / 10
            buf[pos] = UInt8(48 &+ h)
            buf[pos &+ 1] = UInt8(48 &+ t)
            buf[pos &+ 2] = UInt8(48 &+ (rem &- t &* 10))
            return pos &+ 3
        } else if value >= 10 {
            let t = value / 10
            buf[pos] = UInt8(48 &+ t)
            buf[pos &+ 1] = UInt8(48 &+ (value &- t &* 10))
            return pos &+ 2
        } else {
            buf[pos] = UInt8(48 &+ value)
            return pos &+ 1
        }
    }

    /// POSIX `%.3f` without allocating a `Locale` or formatting through `NSString`.
    static func fixed3(_ value: Double) -> String {
        guard value.isFinite else {
            return String(format: "%.3f", locale: posixLocale, value)
        }
        let mag = abs(value)
        guard mag < 1_000_000_000_000.0 else {
            return String(format: "%.3f", locale: posixLocale, value)
        }
        let scaled = mag * 1000.0
        let rounded = scaled.rounded(.toNearestOrEven)
        // Guard against exact half-way ties where binary64 representation differs from decimal rounding.
        guard abs(scaled - rounded) < 0.499_999_999 else {
            return String(format: "%.3f", locale: posixLocale, value)
        }
        let total = UInt64(rounded)
        let intPart = total / 1000
        let fracPart = Int(total &- intPart &* 1000)
        let negative = value.sign == .minus
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 24) { buf in
            var end = 24
            let f0 = fracPart / 100
            let rem = fracPart &- f0 &* 100
            let f1 = rem / 10
            let f2 = rem &- f1 &* 10
            end &-= 1; buf[end] = UInt8(48 &+ f2)
            end &-= 1; buf[end] = UInt8(48 &+ f1)
            end &-= 1; buf[end] = UInt8(48 &+ f0)
            end &-= 1; buf[end] = 0x2E // '.'
            if intPart == 0 {
                end &-= 1
                buf[end] = 48
            } else {
                var n = intPart
                while n > 0 {
                    let q = n / 10
                    end &-= 1
                    buf[end] = UInt8(48 &+ Int(n &- q &* 10))
                    n = q
                }
            }
            if negative {
                end &-= 1
                buf[end] = 0x2D // '-'
            }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[end..<24]), as: UTF8.self)
        }
    }

    /// Fast UTF-8 path for `WebTheme.appFontStack(_:)`.
    static func appFontStack(_ family: String?) -> String {
        guard var family else { return "" }
        return family.withUTF8 { buf -> String in
            let count = buf.count
            if count == 0 { return "" }
            var start = 0
            var end = count
            while start < end && (buf[start] == 0x20 || buf[start] == 0x09) { start &+= 1 }
            while end > start && (buf[end &- 1] == 0x20 || buf[end &- 1] == 0x09) { end &-= 1 }
            if start == end { return "" }
            if buf[start] >= 0x80 || buf[end &- 1] >= 0x80 {
                var trimmed = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return "" }
                return trimmed.withUTF8 { formatAppFontSlice($0, start: 0, end: $0.count) }
            }
            return formatAppFontSlice(buf, start: start, end: end)
        }
    }

    private static func formatAppFontSlice(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String {
        var backslashCount = 0
        var i = start
        while i < end {
            let b = buf[i]
            if b == 0x22 || b == 0x3C || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                return ""
            }
            if b == 0x5C {
                backslashCount &+= 1
            } else if b >= 0xC2 {
                // Reject Unicode newlines matching Swift Character.isNewline: U+0085, U+2028, U+2029.
                if b == 0xC2, i &+ 1 < end, buf[i &+ 1] == 0x85 { return "" }
                if b == 0xE2, i &+ 2 < end, buf[i &+ 1] == 0x80, (buf[i &+ 2] == 0xA8 || buf[i &+ 2] == 0xA9) { return "" }
            }
            i &+= 1
        }

        let sliceLen = end &- start
        let stackLen = systemUIStackBytes.count
        let total = 1 &+ sliceLen &+ backslashCount &+ stackLen
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: total) { out in
            out[0] = 0x22
            var pos = 1
            if backslashCount == 0 {
                if let outBase = out.baseAddress, let srcBase = buf.baseAddress { outBase.advanced(by: pos).update(from: srcBase.advanced(by: start), count: sliceLen) }
                pos &+= sliceLen
            } else {
                for j in start..<end {
                    let b = buf[j]
                    if b == 0x5C {
                        out[pos] = 0x5C
                        pos &+= 1
                    }
                    out[pos] = b
                    pos &+= 1
                }
            }
            systemUIStackBytes.withUnsafeBufferPointer { sb in
                if let outBase = out.baseAddress, let sbBase = sb.baseAddress { outBase.advanced(by: pos).update(from: sbBase, count: stackLen) }
            }
            return String(decoding: UnsafeBufferPointer(start: out.baseAddress, count: total), as: UTF8.self)
        }
    }
}
