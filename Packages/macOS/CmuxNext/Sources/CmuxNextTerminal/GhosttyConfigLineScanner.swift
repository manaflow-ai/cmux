import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-Foundation-bridging UTF-8 helpers shared by Ghostty config text parsers
/// (`GhosttyKeyClaims`, `GhosttyConfigDiagnostics`, `GhosttyConfigFontFamily`,
/// `GhosttyConfigWorkingDirectory`, `GhosttyColorOverride+TurnOff`).
nonisolated enum GhosttyConfigLineScanner {
    @inline(__always)
    static func isASCIIWhitespaceTrim(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    @inline(__always)
    static func isASCIILineTrim(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0D
    }

    @inline(__always)
    static func isASCIINewline(_ b: UInt8) -> Bool {
        b >= 0x0A && b <= 0x0D
    }

    /// True if `buf` contains no Unicode non-ASCII newline (U+0085, U+2028, U+2029).
    /// Almost every config file is ASCII or UTF-8 without NEL/LS/PS.
    @inline(__always)
    static func hasNonASCIINewline(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        var i = 0
        while i < count {
            let b = buf[i]
            if b == 0xC2, i + 1 < count, buf[i + 1] == 0x85 { return true }
            if b == 0xE2, i + 2 < count, buf[i + 1] == 0x80, (buf[i + 2] == 0xA8 || buf[i + 2] == 0xA9) { return true }
            i += 1
        }
        return false
    }

    /// Trims ASCII spaces/tabs in `[lo, hi)`. Returns `nil` if a non-ASCII byte sits on a boundary
    /// so callers fall back to Foundation `.whitespaces` for Unicode whitespace parity.
    @inline(__always)
    static func trimASCIIWhitespaces(_ buf: UnsafeBufferPointer<UInt8>, lo start: Int, hi end: Int) -> (Int, Int)? {
        var lo = start
        var hi = end
        while lo < hi, isASCIIWhitespaceTrim(buf[lo]) { lo += 1 }
        if lo == hi { return (lo, hi) }
        if buf[lo] >= 0x80 { return nil }
        while hi > lo, isASCIIWhitespaceTrim(buf[hi - 1]) { hi -= 1 }
        if buf[hi - 1] >= 0x80 { return nil }
        return (lo, hi)
    }

    /// Trims `" \t\r"` in `[lo, hi)` (exact match to `GhosttyColorOverride.lineTrimSet`, always pure ASCII).
    @inline(__always)
    static func trimLineSet(_ buf: UnsafeBufferPointer<UInt8>, lo start: Int, hi end: Int) -> (Int, Int) {
        var lo = start
        var hi = end
        while lo < hi, isASCIILineTrim(buf[lo]) { lo += 1 }
        while hi > lo, isASCIILineTrim(buf[hi - 1]) { hi -= 1 }
        return (lo, hi)
    }

    @inline(__always)
    static func equals(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int, _ literal: StaticString) -> Bool {
        let len = hi - lo
        guard len == literal.utf8CodeUnitCount, let base = buf.baseAddress else { return false }
        return memcmp(base + lo, literal.utf8Start, len) == 0
    }

    @inline(__always)
    static func findByte(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int, byte: UInt8) -> Int? {
        guard lo < hi, let base = buf.baseAddress, let hit = memchr(base + lo, Int32(byte), hi - lo) else { return nil }
        return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
    }

    @inline(__always)
    static func decode(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int) -> String {
        guard lo < hi else { return "" }
        return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
    }

    nonisolated static func unsupportedKeybindActions(in text: String) -> [(Int, (name: String, support: GhosttyUnsupported))] {
        var copy = text
        let fast: [(Int, (name: String, support: GhosttyUnsupported))]? = copy.withUTF8 { buf in
            let count = buf.count
            var found: [(Int, (name: String, support: GhosttyUnsupported))] = []
            var lineNumber = 1
            var lineStart = 0
            var i = 0
            var prevCR = false
            while i <= count {
                let atEnd = (i == count)
                if atEnd || (buf[i] == 0x0A && !prevCR) {
                    let (lo, hi) = GhosttyConfigLineScanner.trimLineSet(buf, lo: lineStart, hi: i)
                    if hi - lo >= 9, buf[lo] == 0x6B, // 'k'
                       let eq = GhosttyConfigLineScanner.findByte(buf, lo: lo, hi: hi, byte: 0x3D) {
                        guard let (kLo, kHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: lo, hi: eq) else { return nil }
                        if GhosttyConfigLineScanner.equals(buf, lo: kLo, hi: kHi, "keybind") {
                            guard let (rawVLo, rawVHi) = GhosttyConfigLineScanner.trimASCIIWhitespaces(buf, lo: eq + 1, hi: hi) else { return nil }
                            var vLo = rawVLo, vHi = rawVHi
                            if vHi - vLo >= 2, buf[vLo] == 0x22, buf[vHi - 1] == 0x22 { vLo += 1; vHi -= 1 }
                            if let action = keybindAction(GhosttyConfigLineScanner.decode(buf, lo: vLo, hi: vHi)) {
                                let name: String
                                if let colon = action.firstIndex(of: ":") {
                                    let head = action[..<colon]
                                    name = head.isEmpty ? action : String(head)
                                } else {
                                    name = action
                                }
                                if let support = GhosttyActionSupport.unsupported[name] {
                                    found.append((lineNumber, (name, support)))
                                }
                            }
                        }
                    }
                    lineNumber += 1
                    lineStart = i + 1
                    prevCR = false
                } else {
                    prevCR = (buf[i] == 0x0D)
                }
                i += 1
            }
            return found
        }
        if let fast { return fast }
        var found: [(Int, (name: String, support: GhosttyUnsupported))] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: GhosttyColorOverride.lineTrimSet)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "="),
                  line[..<equals].trimmingCharacters(in: .whitespaces) == "keybind" else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            guard let action = keybindAction(value) else { continue }
            let name = action.split(separator: ":", maxSplits: 1).first.map(String.init) ?? action
            if let support = GhosttyActionSupport.unsupported[name] { found.append((index + 1, (name, support))) }
        }
        return found
    }

    /// The action of one `keybind` value, or nil (`clear`, no action).
    private nonisolated static func keybindAction(_ value: String) -> String? {
        var input = Substring(value)
        while let colon = input.firstIndex(of: ":") {
            let flag = input[..<colon]
            if flag == "global" || flag == "all" || flag == "unconsumed" || flag == "performable" {
                input = input[input.index(after: colon)...]
            } else {
                break
            }
        }
        var search = input.startIndex
        while let equals = input[search...].firstIndex(of: "=") {
            let next = input.index(after: equals)
            if next < input.endIndex, input[next] == "+" || input[next] == "=" {
                search = next
                continue
            }
            let tail = input[next...]
            let utf8 = tail.utf8
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end, utf8[start] == 0x20 || utf8[start] == 0x09 { start = utf8.index(after: start) }
            if start < end, utf8[start] < 0x80 {
                while end > start {
                    let prev = utf8.index(before: end)
                    let b = utf8[prev]
                    if b == 0x20 || b == 0x09 { end = prev } else if b >= 0x80 { start = end; break } else { break }
                }
                if start < end { return String(tail[start..<end]) }
                if start == utf8.endIndex { return nil }
            }
            let action = tail.trimmingCharacters(in: .whitespaces)
            return action.isEmpty ? nil : action
        }
        return nil
    }
}
