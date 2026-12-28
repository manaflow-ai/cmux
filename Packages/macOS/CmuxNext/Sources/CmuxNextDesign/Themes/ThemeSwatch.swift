package import CmuxNextDesign
import Foundation
import CmuxNextDesignTokens

/// A theme's swatch strip for the theme pickers (R98): its background, ANSI
/// red, green, yellow, blue, magenta and cyan, then its foreground, read
/// from the Ghostty theme file. `ThemeCatalog` reads every theme file once,
/// off the main thread, and keeps the strips.
package nonisolated struct ThemeSwatch {
    package nonisolated init() {}
    /// The ANSI entries a strip shows, in order.
    package static let paletteIndices = [1, 2, 3, 4, 5, 6]

    private static let hexNibble: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = c &- UInt8(ascii: "0") }
        for c in UInt8(ascii: "a")...UInt8(ascii: "f") { table[Int(c)] = 10 &+ (c &- UInt8(ascii: "a")) }
        for c in UInt8(ascii: "A")...UInt8(ascii: "F") { table[Int(c)] = 10 &+ (c &- UInt8(ascii: "A")) }
        return table
    }()

    /// The strip in a Ghostty theme file's text; empty when it sets no color.
    package static func strip(themeFile text: String) -> [ThemeRGB] {
        var background: ThemeRGB?
        var foreground: ThemeRGB?
        var p1: ThemeRGB?
        var p2: ThemeRGB?
        var p3: ThemeRGB?
        var p4: ThemeRGB?
        var p5: ThemeRGB?
        var p6: ThemeRGB?

        var mutableText = text
        mutableText.withUTF8 { buf in
            let count = buf.count
            var pos = 0
            while pos < count {
                // Skip newline bytes (matching Swift Character.isNewline: \n, \v, \f, \r, U+0085, U+2028, U+2029).
                let nlLen = newlineLength(buf, at: pos, count: count)
                if nlLen > 0 {
                    pos &+= nlLen
                    continue
                }
                let lineStart = pos
                while pos < count && newlineLength(buf, at: pos, count: count) == 0 {
                    pos &+= 1
                }
                let lineEnd = pos

                // Match `line.split(separator: "=", maxSplits: 1)` (omittingEmptySubsequences: true).
                var kStart = lineStart
                while kStart < lineEnd && buf[kStart] == 0x3D { kStart &+= 1 }
                var eq = kStart
                while eq < lineEnd && buf[eq] != 0x3D { eq &+= 1 }
                if eq >= lineEnd { continue }
                var vStart = eq &+ 1
                while vStart < lineEnd && buf[vStart] == 0x3D { vStart &+= 1 }
                if vStart >= lineEnd { continue }

                let (tkStart, tkEnd) = trimWhitespaces(buf, start: kStart, end: eq)
                let keyLen = tkEnd &- tkStart

                if keyLen == 10 && matchesASCII(buf, start: tkStart, "background") {
                    let (tvStart, tvEnd) = trimWhitespaces(buf, start: vStart, end: lineEnd)
                    background = parseCSSHex(buf, start: tvStart, end: tvEnd)
                } else if keyLen == 10 && matchesASCII(buf, start: tkStart, "foreground") {
                    let (tvStart, tvEnd) = trimWhitespaces(buf, start: vStart, end: lineEnd)
                    foreground = parseCSSHex(buf, start: tvStart, end: tvEnd)
                } else if keyLen == 7 && matchesASCII(buf, start: tkStart, "palette") {
                    let (tvStart, tvEnd) = trimWhitespaces(buf, start: vStart, end: lineEnd)
                    // Match `value.split(separator: "=", maxSplits: 1)` (omittingEmptySubsequences: true).
                    var idxStart = tvStart
                    while idxStart < tvEnd && buf[idxStart] == 0x3D { idxStart &+= 1 }
                    var peq = idxStart
                    while peq < tvEnd && buf[peq] != 0x3D { peq &+= 1 }
                    if peq >= tvEnd { continue }
                    var cStart = peq &+ 1
                    while cStart < tvEnd && buf[cStart] == 0x3D { cStart &+= 1 }
                    if cStart >= tvEnd { continue }

                    let (tiStart, tiEnd) = trimWhitespaces(buf, start: idxStart, end: peq)
                    guard let index = parsePaletteIndex1to6(buf, start: tiStart, end: tiEnd) else { continue }
                    let (tcStart, tcEnd) = trimWhitespaces(buf, start: cStart, end: tvEnd)
                    guard let color = parseCSSHex(buf, start: tcStart, end: tcEnd) else { continue }
                    switch index {
                    case 1: p1 = color
                    case 2: p2 = color
                    case 3: p3 = color
                    case 4: p4 = color
                    case 5: p5 = color
                    case 6: p6 = color
                    default: break
                    }
                }
            }
        }

        var result: [ThemeRGB] = []
        result.reserveCapacity(8)
        if let background { result.append(background) }
        if let p1 { result.append(p1) }
        if let p2 { result.append(p2) }
        if let p3 { result.append(p3) }
        if let p4 { result.append(p4) }
        if let p5 { result.append(p5) }
        if let p6 { result.append(p6) }
        if let foreground { result.append(foreground) }
        return result
    }

    @inline(__always)
    private static func newlineLength(_ buf: UnsafeBufferPointer<UInt8>, at pos: Int, count: Int) -> Int {
        let b = buf[pos]
        if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C { return 1 }
        if b == 0xC2 && pos &+ 1 < count && buf[pos &+ 1] == 0x85 { return 2 }
        if b == 0xE2 && pos &+ 2 < count && buf[pos &+ 1] == 0x80 && (buf[pos &+ 2] == 0xA8 || buf[pos &+ 2] == 0xA9) { return 3 }
        return 0
    }

    @inline(__always)
    private static func trimWhitespaces(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (Int, Int) {
        var s = start
        var e = end
        while s < e && (buf[s] == 0x20 || buf[s] == 0x09) { s &+= 1 }
        while e > s && (buf[e &- 1] == 0x20 || buf[e &- 1] == 0x09) { e &-= 1 }
        if s < e && (buf[s] >= 0x80 || buf[e &- 1] >= 0x80) {
            return trimUnicodeWhitespaces(buf, start: s, end: e)
        }
        return (s, e)
    }

    private static func trimUnicodeWhitespaces(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (Int, Int) {
        let slice = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        let trimmed = slice.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return (start, start) }
        let leadCount = slice.utf8.count - slice.drop(while: { $0.unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains) }).utf8.count
        let trimmedCount = trimmed.utf8.count
        return (start &+ leadCount, start &+ leadCount &+ trimmedCount)
    }

    @inline(__always)
    private static func matchesASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, _ literal: StaticString) -> Bool {
        literal.withUTF8Buffer { lit in
            for i in 0..<lit.count {
                if buf[start &+ i] != lit[i] { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func parsePaletteIndex1to6(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        var i = start
        guard i < end else { return nil }
        if buf[i] == 0x2B { // '+'
            i &+= 1
            guard i < end else { return nil }
        }
        var value = 0
        while i < end {
            let b = buf[i]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            let digit = Int(b &- 0x30)
            if value > 6 { return nil }
            value = value &* 10 &+ digit
            i &+= 1
        }
        return (value >= 1 && value <= 6) ? value : nil
    }

    @inline(__always)
    private static func parseCSSHex(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> ThemeRGB? {
        var s = start
        if s < end && buf[s] == 0x23 { s &+= 1 } // '#'
        let len = end &- s
        if len == 6 {
            let r0 = hexNibble[Int(buf[s])], r1 = hexNibble[Int(buf[s &+ 1])]
            let g0 = hexNibble[Int(buf[s &+ 2])], g1 = hexNibble[Int(buf[s &+ 3])]
            let b0 = hexNibble[Int(buf[s &+ 4])], b1 = hexNibble[Int(buf[s &+ 5])]
            if (r0 | r1 | g0 | g1 | b0 | b1) & 0xF0 != 0 { return nil }
            let hex = (UInt32(r0) << 20) | (UInt32(r1) << 16) | (UInt32(g0) << 12) | (UInt32(g1) << 8) | (UInt32(b0) << 4) | UInt32(b1)
            return ThemeRGB(hex: hex, alpha: 1)
        } else if len == 3 {
            let r = hexNibble[Int(buf[s])], g = hexNibble[Int(buf[s &+ 1])], b = hexNibble[Int(buf[s &+ 2])]
            if (r | g | b) & 0xF0 != 0 { return nil }
            let hex = (UInt32(r) * 17) << 16 | (UInt32(g) * 17) << 8 | (UInt32(b) * 17)
            return ThemeRGB(hex: hex, alpha: 1)
        } else if len == 8 {
            let r0 = hexNibble[Int(buf[s])], r1 = hexNibble[Int(buf[s &+ 1])]
            let g0 = hexNibble[Int(buf[s &+ 2])], g1 = hexNibble[Int(buf[s &+ 3])]
            let b0 = hexNibble[Int(buf[s &+ 4])], b1 = hexNibble[Int(buf[s &+ 5])]
            let a0 = hexNibble[Int(buf[s &+ 6])], a1 = hexNibble[Int(buf[s &+ 7])]
            if (r0 | r1 | g0 | g1 | b0 | b1 | a0 | a1) & 0xF0 != 0 { return nil }
            let hex = (UInt32(r0) << 20) | (UInt32(r1) << 16) | (UInt32(g0) << 12) | (UInt32(g1) << 8) | (UInt32(b0) << 4) | UInt32(b1)
            let alpha = Double((UInt32(a0) << 4) | UInt32(a1)) / 255
            return ThemeRGB(hex: hex, alpha: alpha)
        }
        return nil
    }
}
