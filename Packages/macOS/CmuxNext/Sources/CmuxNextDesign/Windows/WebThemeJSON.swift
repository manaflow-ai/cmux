import Foundation

/// Pure-Swift sorted UTF-8 JSON serializer for ``WebTheme``.
/// Matches `JSONSerialization.data(withJSONObject:options: [.sortedKeys])` byte-for-byte
/// (including `NSString` numeric collation order and `/` escaping) without bridging
/// dictionaries to Objective-C `NSDictionary`/`NSString` graphs.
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
        appendTransitionMap(theme.transition, to: &out)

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
        appendPaletteMap(terminal.palette, to: &out)

        appendLiteralKey("selectionBackground", to: &out)
        appendJSONString(terminal.selectionBackground, to: &out)

        appendLiteralKey("type", to: &out)
        appendJSONString(terminal.type, to: &out)
        out.append(0x7D)
    }

    /// Fast path for standard `"0"..."15"` ANSI palette keys in exact `NSNumericSearch` order (`"0".."9","10".."15"`).
    private static func appendPaletteMap(_ map: [String: String], to out: inout [UInt8]) {
        let count = map.count
        if count <= 16 {
            var matched = 0
            for i in 0..<count where map[WebThemeFormat.paletteKeys[i]] != nil { matched &+= 1 }
            if matched == count {
                out.append(0x7B)
                for i in 0..<count {
                    if i != 0 { out.append(0x2C) }
                    let key = WebThemeFormat.paletteKeys[i]
                    appendJSONString(key, to: &out)
                    out.append(0x3A)
                    appendJSONString(map[key]!, to: &out)
                }
                out.append(0x7D)
                return
            }
        }
        appendStringMap(map, to: &out)
    }

    /// Fast path for the standard 3-key transition dictionary (`duration`, `easing`, `space`).
    private static func appendTransitionMap(_ map: [String: String], to out: inout [UInt8]) {
        if map.count == 3, let d = map["duration"], let e = map["easing"], let s = map["space"] {
            out.append(0x7B)
            appendLiteralKey("duration", to: &out, first: true)
            appendJSONString(d, to: &out)
            appendLiteralKey("easing", to: &out)
            appendJSONString(e, to: &out)
            appendLiteralKey("space", to: &out)
            appendJSONString(s, to: &out)
            out.append(0x7D)
            return
        }
        appendStringMap(map, to: &out)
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
            pairs.sort { jsonKeyLessThan($0.0, $1.0) }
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
            pairs.sort { jsonKeyLessThan($0.0, $1.0) }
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

    /// Matches Apple Foundation's `JSONSerialization(.sortedKeys)` key ordering (`compare(_:options: .numeric)`),
    /// with a zero-bridging contiguous UTF-8 byte fast path for lowercase ASCII CSS/identifier keys (`a-z`, `-`).
    @inline(__always)
    private static func jsonKeyLessThan(_ a: String, _ b: String) -> Bool {
        let fast: Bool? = a.utf8.withContiguousStorageIfAvailable { abuf in
            b.utf8.withContiguousStorageIfAvailable { bbuf -> Bool? in
                let ac = abuf.count
                let bc = bbuf.count
                let n = min(ac, bc)
                var i = 0
                while i < n {
                    let ab = abuf[i]
                    let bb = bbuf[i]
                    if !isSimpleKeyByte(ab) || !isSimpleKeyByte(bb) { return nil }
                    if ab != bb { return ab < bb }
                    i &+= 1
                }
                if ac < bc {
                    return isSimpleKeyByte(bbuf[n]) ? true : nil
                } else if ac > bc {
                    return isSimpleKeyByte(abuf[n]) ? false : nil
                }
                return false
            } ?? nil
        } ?? nil
        if let fast { return fast }
        return (a as NSString).compare(b, options: [.numeric]) == .orderedAscending
    }

    /// Lowercase ASCII letters and `-` sort identically in raw UTF-8 and in Foundation's `compare(_:options: .numeric)`
    /// (`'-'` = 0x2D < `'a'...'z'` = 0x61...0x7A in both Unicode UCA and ASCII).
    @inline(__always)
    private static func isSimpleKeyByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || b == 0x2D
    }

    @inline(__always)
    private static func appendJSONString(_ string: String, to out: inout [UInt8]) {
        out.append(0x22)
        let handled: Bool = string.utf8.withContiguousStorageIfAvailable { buf in
            appendEscapedUTF8(buf, to: &out)
            return true
        } ?? false
        if !handled {
            var copy = string
            copy.withUTF8 { buf in
                appendEscapedUTF8(buf, to: &out)
            }
        }
        out.append(0x22)
    }

    private static func appendEscapedUTF8(_ buf: UnsafeBufferPointer<UInt8>, to out: inout [UInt8]) {
        let count = buf.count
        var runStart = 0
        var i = 0
        while i < count {
            let b = buf[i]
            if b < 0x20 || b == 0x22 || b == 0x5C || b == 0x2F {
                if runStart < i {
                    out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<i]))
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
                i &+= 1
                runStart = i
            } else {
                i &+= 1
            }
        }
        if runStart < count {
            out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<count]))
        }
    }
}
