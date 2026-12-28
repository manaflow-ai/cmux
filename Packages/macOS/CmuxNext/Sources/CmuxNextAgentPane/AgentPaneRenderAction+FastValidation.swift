import Darwin
import Foundation

nonisolated extension AgentPaneRenderActionValidator {
    /// True if `text` contains NUL, carriage return, tab, ESC, backspace, DEL, C0/C1 controls
    /// (except `\n` when `allowNewlines` is true), Unicode line/paragraph separators, BiDi
    /// controls, invisible filler characters (Hangul fillers / Braille blank), or Unicode Format
    /// (`\p{Cf}`) characters.
    static func containsForbiddenCharacters(_ text: String, allowNewlines: Bool) -> Bool {
        var text = text
        let asciiResult: Bool? = text.withUTF8 { bytes -> Bool? in
            guard let base = bytes.baseAddress else { return false }
            let n = bytes.count
            for i in 0..<n {
                let b = base[i]
                if b < 0x80 {
                    if b < 0x20 {
                        if allowNewlines && b == 0x0A { continue }
                        return true
                    }
                    if b == 0x7F { return true }
                } else {
                    return nil
                }
            }
            return false
        }
        if let asciiResult { return asciiResult }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0 || v == 0x0D || v == 0x1B || v == 0x08 || v == 0x7F { return true }
            if v < 0x20 {
                if allowNewlines && v == 0x0A { continue }
                return true
            }
            if (0x80...0x9F).contains(v) { return true }
            if v == 0x2028 || v == 0x2029 { return true }
            if v == 0x061C || (0x200E...0x200F).contains(v) || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) {
                return true
            }
            // Invisible visual-spoofing fillers (Hangul fillers, Braille Pattern Blank) and non-ASCII spaces (Zs)
            if v == 0x115F || v == 0x1160 || v == 0x3164 || v == 0xFFA0 || v == 0x2800 { return true }
            if scalar.properties.generalCategory == .spaceSeparator && v != 0x20 { return true }
            if scalar.properties.generalCategory == .format { return true }
        }
        return false
    }

    static func validateCommand(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= maximumCommandBytes,
              !containsForbiddenCharacters(raw, allowNewlines: true) else {
            return nil
        }
        var copy = raw
        let fast: Bool? = copy.withUTF8 { bytes -> Bool? in
            guard let base = bytes.baseAddress else { return false }
            let n = bytes.count
            var hasNonWS = false
            var lineCount = 1
            var spaceRun = 0
            var lineHasNonSpace = false
            var consecutiveBlank = 0
            for i in 0..<n {
                let b = base[i]
                if b >= 0x80 { return nil }
                if b == 0x0A {
                    lineCount += 1
                    if lineCount > maximumCommandLines { return false }
                    if !lineHasNonSpace {
                        consecutiveBlank += 1
                        if consecutiveBlank > maximumConsecutiveBlankLines { return false }
                    } else {
                        consecutiveBlank = 0
                    }
                    spaceRun = 0
                    lineHasNonSpace = false
                } else if b == 0x20 {
                    spaceRun += 1
                    if spaceRun > maximumConsecutiveSpaces { return false }
                } else {
                    hasNonWS = true
                    lineHasNonSpace = true
                    spaceRun = 0
                }
            }
            if !lineHasNonSpace {
                consecutiveBlank += 1
                if consecutiveBlank > maximumConsecutiveBlankLines { return false }
            }
            return hasNonWS
        }
        if let fast { return fast ? raw : nil }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= maximumCommandLines else { return nil }
        var consecutiveBlank = 0
        for line in lines {
            // Reject wide runs of consecutive spaces that could push payload tails off-screen.
            var spaceRun = 0
            for ch in line {
                if ch == " " {
                    spaceRun += 1
                    if spaceRun > maximumConsecutiveSpaces { return nil }
                } else {
                    spaceRun = 0
                }
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                consecutiveBlank += 1
                if consecutiveBlank > maximumConsecutiveBlankLines { return nil }
            } else {
                consecutiveBlank = 0
            }
        }
        return raw
    }

    /// True when `normalized` (lowercased, brackets & trailing dot stripped) resolves to loopback
    /// or unspecified (`localhost`, `*.localhost`, `127.0.0.0/8`, `0.0.0.0`, `::1`, `::`,
    /// `::ffff:127.0.0.0/104`, `::ffff:0.0.0.0`).
    static func isLoopbackHost(_ normalized: String) -> Bool {
        if normalized == "localhost" || normalized.hasSuffix(".localhost") { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, normalized, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            return (ip >> 24) == 127 || ip == 0
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, normalized, &addr6) == 1 {
            return withUnsafeBytes(of: addr6) { bytes in
                guard bytes.count == 16 else { return false }
                var zero10 = true
                for i in 0..<10 where bytes[i] != 0 { zero10 = false; break }
                if !zero10 { return false }
                if bytes[10] == 0 && bytes[11] == 0 && bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 {
                    return bytes[15] == 0 || bytes[15] == 1
                }
                if bytes[10] == 0xFF && bytes[11] == 0xFF {
                    return bytes[12] == 127 || (bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 0)
                }
                return false
            }
        }
        return false
    }
}
