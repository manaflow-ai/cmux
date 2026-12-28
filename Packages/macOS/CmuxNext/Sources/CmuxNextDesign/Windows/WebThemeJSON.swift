/// Pure-Swift sorted UTF-8 JSON serializer for ``WebTheme``.
/// Matches `JSONSerialization.data(withJSONObject:options: [.sortedKeys])` byte-for-byte
/// without bridging dictionaries to Objective-C `NSDictionary`/`NSString` graphs.
nonisolated enum WebThemeJSON {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func payloadJSON(for theme: WebTheme) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(4096)
        out.append(0x7B) // '{'

        appendLiteralKey("appFont", to: &out, first: true)
        appendJSONString(theme.appFont, to: &out)

        appendLiteralKey("colorScheme", to: &out)
        appendJSONString(theme.colorScheme, to: &out)

        if !theme.decorations.isEmpty {
            appendLiteralKey("decorations", to: &out)
            appendStringMap(theme.decorations, to: &out)
        }
        if !theme.experiments.isEmpty {
            appendLiteralKey("experiments", to: &out)
            appendBoolMap(theme.experiments, to: &out)
        }

        appendLiteralKey("fontSmoothing", to: &out)
        appendJSONString(theme.fontSmoothing, to: &out)

        appendLiteralKey("glass", to: &out)
        appendJSONString(theme.glass, to: &out)

        appendLiteralKey("glassLevels", to: &out)
        appendJSONString(theme.glassLevels, to: &out)

        appendLiteralKey("motion", to: &out)
        appendJSONString(theme.motion, to: &out)

        appendLiteralKey("scrollers", to: &out)
        appendJSONString(theme.scrollers, to: &out)

        if !theme.slots.isEmpty {
            appendLiteralKey("slots", to: &out)
            appendStringMap(theme.slots, to: &out)
        }

        appendLiteralKey("statusIndicators", to: &out)
        appendJSONString(theme.statusIndicators, to: &out)

        appendLiteralKey("terminal", to: &out)
        appendTerminal(theme.terminal, to: &out)

        appendLiteralKey("transition", to: &out)
        appendStringMap(theme.transition, to: &out)

        appendLiteralKey("variables", to: &out)
        appendStringMap(theme.variables, to: &out)

        if theme.wallpaperLight {
            appendLiteralKey("wallpaperLight", to: &out)
            out.append(contentsOf: "true".utf8)
        }

        appendLiteralKey("workingLook", to: &out)
        appendJSONString(theme.workingLook, to: &out)

        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    static func sortedStringMapJSON(_ map: [String: String]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(map.count * 32 + 2)
        appendStringMap(map, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    private static func appendTerminal(_ terminal: WebTheme.Terminal, to out: inout [UInt8]) {
        out.append(0x7B)
        appendLiteralKey("background", to: &out, first: true)
        appendJSONString(terminal.background, to: &out)

        appendLiteralKey("fallbackFamilies", to: &out)
        out.append(0x5B) // '['
        for i in terminal.fallbackFamilies.indices {
            if i != terminal.fallbackFamilies.startIndex { out.append(0x2C) }
            appendJSONString(terminal.fallbackFamilies[i], to: &out)
        }
        out.append(0x5D) // ']'

        appendLiteralKey("fontFamily", to: &out)
        if let family = terminal.fontFamily {
            appendJSONString(family, to: &out)
        } else {
            out.append(contentsOf: "null".utf8)
        }

        appendLiteralKey("foreground", to: &out)
        appendJSONString(terminal.foreground, to: &out)

        appendLiteralKey("palette", to: &out)
        appendStringMap(terminal.palette, to: &out)

        appendLiteralKey("selectionBackground", to: &out)
        appendJSONString(terminal.selectionBackground, to: &out)

        appendLiteralKey("type", to: &out)
        appendJSONString(terminal.type, to: &out)
        out.append(0x7D)
    }

    @inline(__always)
    private static func appendLiteralKey(_ key: StaticString, to out: inout [UInt8], first: Bool = false) {
        if !first { out.append(0x2C) }
        out.append(0x22)
        key.withUTF8Buffer { out.append(contentsOf: $0) }
        out.append(0x22)
        out.append(0x3A)
    }

    private static func appendStringMap(_ map: [String: String], to out: inout [UInt8]) {
        out.append(0x7B)
        if !map.isEmpty {
            var pairs: [(String, String)] = []
            pairs.reserveCapacity(map.count)
            for (k, v) in map { pairs.append((k, v)) }
            pairs.sort { nsLiteralLessThan($0.0, $1.0) }
            for i in pairs.indices {
                if i != 0 { out.append(0x2C) }
                appendJSONString(pairs[i].0, to: &out)
                out.append(0x3A)
                appendJSONString(pairs[i].1, to: &out)
            }
        }
        out.append(0x7D)
    }

    private static func appendBoolMap(_ map: [String: Bool], to out: inout [UInt8]) {
        out.append(0x7B)
        if !map.isEmpty {
            var pairs: [(String, Bool)] = []
            pairs.reserveCapacity(map.count)
            for (k, v) in map { pairs.append((k, v)) }
            pairs.sort { nsLiteralLessThan($0.0, $1.0) }
            for i in pairs.indices {
                if i != 0 { out.append(0x2C) }
                appendJSONString(pairs[i].0, to: &out)
                out.append(0x3A)
                if pairs[i].1 {
                    out.append(contentsOf: "true".utf8)
                } else {
                    out.append(contentsOf: "false".utf8)
                }
            }
        }
        out.append(0x7D)
    }

    /// Matches `NSString.compare(_:options: .literal)` (UTF-16 code unit order) used by `JSONSerialization(.sortedKeys)`,
    /// with a zero-overhead raw UTF-8 byte comparison fast path.
    @inline(__always)
    private static func nsLiteralLessThan(_ a: String, _ b: String) -> Bool {
        let au = a.utf8
        let bu = b.utf8
        var ai = au.startIndex
        var bi = bu.startIndex
        let ae = au.endIndex
        let be = bu.endIndex
        while ai < ae && bi < be {
            let ab = au[ai]
            let bb = bu[bi]
            if ab != bb {
                // UTF-8 byte order matches UTF-16 code unit order except between U+E000..U+FFFF (0xEE..0xEF)
                // and supplementary code points U+10000..U+10FFFF (0xF0..0xF4).
                if ab >= 0xEE && bb >= 0xEE {
                    return a.utf16.lexicographicallyPrecedes(b.utf16)
                }
                return ab < bb
            }
            ai = au.index(after: ai)
            bi = bu.index(after: bi)
        }
        return ai == ae && bi < be
    }

    private static func appendJSONString(_ string: String, to out: inout [UInt8]) {
        out.append(0x22)
        let utf8 = string.utf8
        var runStart = utf8.startIndex
        var i = runStart
        let end = utf8.endIndex
        while i < end {
            let b = utf8[i]
            if b < 0x20 || b == 0x22 || b == 0x5C || b == 0x2F {
                if runStart < i {
                    out.append(contentsOf: utf8[runStart..<i])
                }
                out.append(0x5C)
                switch b {
                case 0x22: out.append(0x22) // \"
                case 0x5C: out.append(0x5C) // \\
                case 0x2F: out.append(0x2F) // \/
                case 0x08: out.append(0x62) // \b
                case 0x0C: out.append(0x66) // \f
                case 0x0A: out.append(0x6E) // \n
                case 0x0D: out.append(0x72) // \r
                case 0x09: out.append(0x74) // \t
                default:
                    out.append(0x75) // 'u'
                    out.append(0x30) // '0'
                    out.append(0x30) // '0'
                    out.append(hexDigits[Int(b >> 4)])
                    out.append(hexDigits[Int(b & 0x0F)])
                }
                i = utf8.index(after: i)
                runStart = i
            } else {
                i = utf8.index(after: i)
            }
        }
        if runStart < end {
            out.append(contentsOf: utf8[runStart..<end])
        }
        out.append(0x22)
    }
}
