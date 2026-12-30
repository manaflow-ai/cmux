import CmuxNextCompat
import Foundation

/// An sRGB colour as CSS writes it in an SVG document (0...1 components).
nonisolated struct SVGColor: Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// `#rgb`, `#rrggbb`, `#rrggbbaa` (alpha ignored), `rgb(r, g, b)`, `white` or `black`; nil otherwise.
    init?(css: String) {
        self.init(cssSlice: Substring(css))
    }

    init?(cssSlice css: Substring) {
        let utf8 = css.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 { utf8.formIndex(after: &start) }
            else if b >= 0x80 {
                let trimmed = css.trimmingCharacters(in: .whitespaces)
                guard let parsed = Self.parseTrimmed(Substring(trimmed)) else { return nil }
                self = parsed
                return
            } else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 { end = prev }
            else if b >= 0x80 {
                let trimmed = css[start..<end].trimmingCharacters(in: .whitespaces)
                guard let parsed = Self.parseTrimmed(Substring(trimmed)) else { return nil }
                self = parsed
                return
            } else { break }
        }
        guard let parsed = Self.parseTrimmed(css[start..<end]) else { return nil }
        self = parsed
    }

    @inline(__always)
    private static func hexNibble(_ b: UInt8) -> UInt32? {
        if b >= 0x30 && b <= 0x39 { return UInt32(b &- 0x30) }
        let low = b | 0x20
        if low >= 0x61 && low <= 0x66 { return UInt32(low &- 0x61 &+ 10) }
        return nil
    }

    private static func parseTrimmed(_ slice: Substring) -> SVGColor? {
        let utf8 = slice.utf8
        let count = utf8.count
        guard count >= 4 else { return nil }
        let first = utf8[utf8.startIndex]
        if first == 0x23 {
            let digitCount = count - 1
            var i = utf8.index(after: utf8.startIndex)
            if digitCount == 3 || digitCount == 4 {
                guard let r = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
                guard let g = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
                guard let b = hexNibble(utf8[i]) else { return nil }
                return SVGColor(red: Double((r << 4) | r) / 255, green: Double((g << 4) | g) / 255, blue: Double((b << 4) | b) / 255)
            }
            guard digitCount == 6 || digitCount == 8 else { return nil }
            guard let r0 = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
            guard let r1 = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
            guard let g0 = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
            guard let g1 = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
            guard let b0 = hexNibble(utf8[i]) else { return nil }; utf8.formIndex(after: &i)
            guard let b1 = hexNibble(utf8[i]) else { return nil }
            return SVGColor(red: Double((r0 << 4) | r1) / 255, green: Double((g0 << 4) | g1) / 255, blue: Double((b0 << 4) | b1) / 255)
        }
        if count == 5 {
            var i = utf8.startIndex
            let b0 = utf8[i] | 0x20; utf8.formIndex(after: &i)
            let b1 = utf8[i] | 0x20; utf8.formIndex(after: &i)
            let b2 = utf8[i] | 0x20; utf8.formIndex(after: &i)
            let b3 = utf8[i] | 0x20; utf8.formIndex(after: &i)
            let b4 = utf8[i] | 0x20
            if b0 == 0x77 && b1 == 0x68 && b2 == 0x69 && b3 == 0x74 && b4 == 0x65 {
                return SVGColor(red: 1, green: 1, blue: 1)
            }
            if b0 == 0x62 && b1 == 0x6C && b2 == 0x61 && b3 == 0x63 && b4 == 0x6B {
                return SVGColor(red: 0, green: 0, blue: 0)
            }
            return nil
        }
        guard count > 5, utf8[utf8.index(before: utf8.endIndex)] == 0x29 else { return nil }
        var i = utf8.startIndex
        guard (utf8[i] | 0x20) == 0x72 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == 0x67 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == 0x62 else { return nil }; utf8.formIndex(after: &i)
        guard utf8[i] == 0x28 else { return nil }; utf8.formIndex(after: &i)
        let innerEnd = utf8.index(before: utf8.endIndex)
        var r = 0.0, g = 0.0, b = 0.0
        var found = 0
        while i < innerEnd && found < 3 {
            while i < innerEnd && (utf8[i] == 0x2C || utf8[i] == 0x20) { utf8.formIndex(after: &i) }
            if i == innerEnd { break }
            let tokStart = i
            while i < innerEnd && utf8[i] != 0x2C && utf8[i] != 0x20 { utf8.formIndex(after: &i) }
            if let num = Double(slice[tokStart..<i]) {
                if found == 0 { r = num }
                else if found == 1 { g = num }
                else { b = num }
                found += 1
            }
        }
        guard found == 3 else { return nil }
        return SVGColor(red: r / 255, green: g / 255, blue: b / 255)
    }

    @inline(__always)
    private static func hexChar(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 &+ nibble) : (0x57 &+ nibble)
    }

    /// `#rrggbb`.
    var hex: String {
        @inline(__always) func byte(_ c: Double) -> UInt8 { UInt8((max(0, min(1, c)) * 255).rounded()) }
        let r = byte(red), g = byte(green), b = byte(blue)
        return String(unsafeUninitializedCapacity: 7) { buf in
            buf[0] = 0x23
            buf[1] = Self.hexChar(r >> 4)
            buf[2] = Self.hexChar(r & 0x0F)
            buf[3] = Self.hexChar(g >> 4)
            buf[4] = Self.hexChar(g & 0x0F)
            buf[5] = Self.hexChar(b >> 4)
            buf[6] = Self.hexChar(b & 0x0F)
            return 7
        }
    }
}
