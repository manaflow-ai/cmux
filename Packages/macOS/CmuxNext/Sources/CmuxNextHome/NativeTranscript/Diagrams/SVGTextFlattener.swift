import Foundation

/// Splits multi-line SVG text into one `<text>` element per line.
///
/// Ondine writes a label as `<text ...><tspan x="0" y="-24">Line</tspan>...</text>`.
/// CoreSVG ignores a `tspan`'s own `x` and `y`, so every line of a label drew
/// on one baseline (a class name over its first member). Each positioned
/// `tspan` becomes a `<text>` with the parent's attributes and the line's
/// position. A `text` whose content is anything else stays as written.
nonisolated struct SVGTextFlattener: Sendable {
    /// `svg` with each label of positioned lines as separate `<text>` elements.
    func flatten(_ svg: String) -> String {
        guard svg.utf8.contains(0x3C), Self.containsTspan(svg) else { return svg }
        let bytes = Array(svg.utf8)
        let n = bytes.count
        var out: [UInt8] = []
        var last = 0
        var i = 0
        while i + 5 < n {
            if bytes[i] == 0x3C && bytes[i + 1] == 0x74 && bytes[i + 2] == 0x65
                && bytes[i + 3] == 0x78 && bytes[i + 4] == 0x74 {
                let afterTag = i + 5
                let nextByte = bytes[afterTag]
                if nextByte == 0x3E || Self.isASCIIWhitespace(nextByte) {
                    var openClose = afterTag
                    while openClose < n && bytes[openClose] != 0x3E { openClose += 1 }
                    if openClose < n {
                        if let result = Self.parseAndFlatten(bytes: bytes, attrStart: afterTag, attrEnd: openClose, contentStart: openClose + 1) {
                            if out.isEmpty { out.reserveCapacity(n + 64) }
                            out.append(contentsOf: bytes[last..<i])
                            out.append(contentsOf: result.flattened)
                            last = result.endIndex
                            i = result.endIndex
                            continue
                        }
                    }
                }
            }
            i += 1
        }
        guard last > 0 else { return svg }
        out.append(contentsOf: bytes[last..<n])
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private static func containsTspan(_ svg: String) -> Bool {
        let bytes = Array(svg.utf8)
        let n = bytes.count
        guard n >= 6 else { return false }
        var i = 0
        let limit = n - 6
        while i <= limit {
            if bytes[i] == 0x3C && bytes[i + 1] == 0x74 && bytes[i + 2] == 0x73
                && bytes[i + 3] == 0x70 && bytes[i + 4] == 0x61 && bytes[i + 5] == 0x6E {
                return true
            }
            i += 1
        }
        return false
    }

    /// The lines as `<text>` elements, or nil when a line has no absolute position (or shifts by `dx`/`dy`).
    private static func parseAndFlatten(bytes: [UInt8], attrStart: Int, attrEnd: Int, contentStart: Int) -> (flattened: [UInt8], endIndex: Int)? {
        let n = bytes.count
        var pos = contentStart
        var spans: [(ownStart: Int, ownEnd: Int, textStart: Int, textEnd: Int)] = []
        spans.reserveCapacity(4)

        while pos + 7 <= n && bytes[pos] == 0x3C && bytes[pos + 1] == 0x74 && bytes[pos + 2] == 0x73
                && bytes[pos + 3] == 0x70 && bytes[pos + 4] == 0x61 && bytes[pos + 5] == 0x6E {
            let ownStart = pos + 6
            var gt = ownStart
            while gt < n && bytes[gt] != 0x3E { gt += 1 }
            guard gt < n else { return nil }
            let textStart = gt + 1
            var lt = textStart
            while lt < n && bytes[lt] != 0x3C { lt += 1 }
            guard lt + 8 <= n && bytes[lt] == 0x3C && bytes[lt + 1] == 0x2F && bytes[lt + 2] == 0x74
                    && bytes[lt + 3] == 0x73 && bytes[lt + 4] == 0x70 && bytes[lt + 5] == 0x61
                    && bytes[lt + 6] == 0x6E && bytes[lt + 7] == 0x3E else { return nil }
            spans.append((ownStart, gt, textStart, lt))
            pos = lt + 8
        }

        guard !spans.isEmpty, pos + 7 <= n,
              bytes[pos] == 0x3C && bytes[pos + 1] == 0x2F && bytes[pos + 2] == 0x74
                && bytes[pos + 3] == 0x65 && bytes[pos + 4] == 0x78 && bytes[pos + 5] == 0x74
                && bytes[pos + 6] == 0x3E else { return nil }

        for span in spans {
            guard Self.hasPositionedAttributes(bytes: bytes, start: span.ownStart, end: span.ownEnd) else { return nil }
        }

        let parent = Self.stripParentPosition(bytes: bytes, start: attrStart, end: attrEnd)
        var out: [UInt8] = []
        out.reserveCapacity(spans.count * (parent.count + 32))
        for span in spans {
            out.append(contentsOf: [0x3C, 0x74, 0x65, 0x78, 0x74])
            out.append(contentsOf: parent)
            out.append(contentsOf: bytes[span.ownStart..<span.ownEnd])
            out.append(0x3E)
            out.append(contentsOf: bytes[span.textStart..<span.textEnd])
            out.append(contentsOf: [0x3C, 0x2F, 0x74, 0x65, 0x78, 0x74, 0x3E])
        }
        return (out, pos + 7)
    }

    private static func hasPositionedAttributes(bytes: [UInt8], start: Int, end: Int) -> Bool {
        var hasX = false
        var hasY = false
        var i = start
        while i + 3 < end {
            if bytes[i] == 0x20 {
                let b1 = bytes[i + 1]
                if b1 == 0x78 && bytes[i + 2] == 0x3D && bytes[i + 3] == 0x22 {
                    hasX = true
                } else if b1 == 0x79 && bytes[i + 2] == 0x3D && bytes[i + 3] == 0x22 {
                    hasY = true
                } else if b1 == 0x64 && (bytes[i + 2] == 0x78 || bytes[i + 2] == 0x79) && bytes[i + 3] == 0x3D {
                    return false
                }
            }
            i += 1
        }
        return hasX && hasY
    }

    private static func stripParentPosition(bytes: [UInt8], start: Int, end: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var i = start
        while i < end {
            if isASCIIWhitespace(bytes[i]) && i + 4 < end
                && (bytes[i + 1] == 0x78 || bytes[i + 1] == 0x79)
                && bytes[i + 2] == 0x3D && bytes[i + 3] == 0x22 {
                var closeQuote = i + 4
                while closeQuote < end && bytes[closeQuote] != 0x22 { closeQuote += 1 }
                if closeQuote < end {
                    i = closeQuote + 1
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }
}
