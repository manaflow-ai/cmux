import Foundation

/// Replaces CSS custom properties in an SVG document with concrete values.
///
/// Ondine's SVG declares its colours as custom properties on the root
/// element's `style` (`--_fg:var(--ondine-fg,#000)`) and its shapes read them
/// (`fill="var(--_fg)"`), which a browser resolves but CoreSVG does not: it
/// logs an error and drops the paint. This resolver substitutes every
/// `var(--name, fallback)` with the host's override for `--name`, else the
/// root's declaration, else the fallback; evaluates `color-mix(in srgb, ...)`
/// to a hex colour; and removes the custom declarations (and the browser sizing
/// ones, ``cssSizing``) from the root style.
/// The result has no `var(` left.
nonisolated struct SVGCustomPropertyResolver: Sendable {
    /// Nesting deeper than this resolves to nothing (a cycle such as `--a:var(--b);--b:var(--a)`).
    static let maxDepth = 16
    /// Root style declarations for a browser's layout (`max-width:100%;height:auto`). CoreSVG refuses
    /// `height:auto` ("Failed to parse height"); the `width` and `height` attributes size the image.
    static let cssSizing: Set<String> = ["width", "height", "max-width", "max-height", "min-width", "min-height"]

    /// `svg` with every custom property resolved.
    ///
    /// - Parameter overrides: values by property name (`"--ondine-fg": "#e1e1e1"`), winning over the
    ///   document's own declarations.
    func resolve(_ svg: String, overrides: [String: String]) -> String {
        var definitions = overrides
        var document = svg
        if let style = rootStyle(in: svg) {
            var kept = ""
            var own: [String: String] = [:]
            Self.forEachSplitOutsideParens(svg[style], on: 0x3B) { declaration in
                let utf8 = declaration.utf8
                guard let colon = utf8.firstIndex(of: 0x3A) else { return }
                let name = Self.trimSpaces(declaration[..<colon])
                let value = Self.trimSpaces(declaration[utf8.index(after: colon)...])
                if name.hasPrefix("--") {
                    own[String(name)] = String(value)
                } else if !Self.isCSSSizing(name) {
                    if !kept.isEmpty { kept.append(";") }
                    kept.append(contentsOf: name)
                    kept.append(":")
                    kept.append(contentsOf: value)
                }
            }
            definitions.merge(own) { override, _ in override }
            document.replaceSubrange(style, with: kept)
        }
        return substitute(Substring(document), definitions, depth: 0)
    }

    /// The value range of the root `<svg>` element's `style` attribute.
    private func rootStyle(in svg: String) -> Range<String.Index>? {
        guard let open = svg.range(of: "<svg"), let end = svg.utf8[open.upperBound...].firstIndex(of: 0x3E) else { return nil }
        guard let attribute = svg.range(of: " style=\"", range: open.upperBound..<end) else { return nil }
        guard let close = svg.utf8[attribute.upperBound..<end].firstIndex(of: 0x22) else { return nil }
        return attribute.upperBound..<close
    }

    /// `text` with each `var(...)` and `color-mix(...)` replaced, in one pass.
    private func substitute(_ text: Substring, _ definitions: [String: String], depth: Int) -> String {
        guard depth <= Self.maxDepth else { return "" }
        guard let firstHit = nextFunction(in: text) else { return String(text) }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var rest = text
        var currentHit: FunctionHit? = firstHit
        while let hit = currentHit {
            out.append(contentsOf: rest[..<hit.start])
            let inner = rest[hit.argumentsStart..<hit.close]
            if hit.isVar {
                let (rawName, rawFallback) = Self.splitTwoOutsideParens(inner, on: 0x2C)
                let name = String(Self.trimSpaces(rawName))
                let fallback = rawFallback.map { Self.trimSpaces($0) } ?? ""
                if let resolved = definitions[name] {
                    out.append(substitute(Substring(resolved), definitions, depth: depth + 1))
                } else {
                    out.append(substitute(fallback, definitions, depth: depth + 1))
                }
            } else {
                let arguments = substitute(inner, definitions, depth: depth + 1)
                if let mixed = mix(arguments) {
                    out.append(mixed)
                } else {
                    out.append("color-mix(")
                    out.append(arguments)
                    out.append(")")
                }
            }
            rest = rest[rest.utf8.index(after: hit.close)...]
            currentHit = nextFunction(in: rest)
        }
        out.append(contentsOf: rest)
        return out
    }

    nonisolated private struct FunctionHit {
        var start: Substring.Index
        var argumentsStart: Substring.Index
        var close: Substring.Index
        var isVar: Bool
    }

    /// The first `var(` or `color-mix(` in `text` and its balanced closing parenthesis.
    private func nextFunction(in text: Substring) -> FunctionHit? {
        let utf8 = text.utf8
        let end = utf8.endIndex
        var i = utf8.startIndex
        var hitStart: Substring.Index?
        var argsStart: Substring.Index?
        var isVar = false

        while i < end {
            let b = utf8[i]
            if b == 0x76 {
                let i1 = utf8.index(after: i)
                if i1 < end && utf8[i1] == 0x61 {
                    let i2 = utf8.index(after: i1)
                    if i2 < end && utf8[i2] == 0x72 {
                        let i3 = utf8.index(after: i2)
                        if i3 < end && utf8[i3] == 0x28 {
                            hitStart = i
                            argsStart = utf8.index(after: i3)
                            isVar = true
                            break
                        }
                    }
                }
            } else if b == 0x63 {
                if Self.matchesColorMixOpen(utf8, at: i) {
                    hitStart = i
                    argsStart = utf8.index(i, offsetBy: 10)
                    isVar = false
                    break
                }
            }
            utf8.formIndex(after: &i)
        }

        guard let start = hitStart, let open = argsStart else { return nil }
        var depth = 1
        var index = open
        while index < end {
            let b = utf8[index]
            if b == 0x28 { depth += 1 }
            else if b == 0x29 {
                depth -= 1
                if depth == 0 { return FunctionHit(start: start, argumentsStart: open, close: index, isVar: isVar) }
            }
            utf8.formIndex(after: &index)
        }
        return nil // unbalanced: left as written
    }

    @inline(__always)
    private static func matchesColorMixOpen(_ utf8: Substring.UTF8View, at start: Substring.Index) -> Bool {
        let end = utf8.endIndex
        var j = start
        guard j < end && utf8[j] == 0x63 else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x6F else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x6C else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x6F else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x72 else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x2D else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x6D else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x69 else { return false }; utf8.formIndex(after: &j)
        guard j < end && utf8[j] == 0x78 else { return false }; utf8.formIndex(after: &j)
        return j < end && utf8[j] == 0x28
    }

    /// `color-mix(in srgb, A p%, B q%)`'s arguments as `#rrggbb`; nil for another form.
    private func mix(_ arguments: String) -> String? {
        var part0: Substring?
        var part1: Substring?
        var part2: Substring?
        var count = 0
        Self.forEachSplitOutsideParens(Substring(arguments), on: 0x2C) { slice in
            let trimmed = Self.trimSpaces(slice)
            if count == 0 { part0 = trimmed }
            else if count == 1 { part1 = trimmed }
            else if count == 2 { part2 = trimmed }
            count += 1
        }
        guard count == 3, let p0 = part0, let p1 = part1, let p2 = part2,
              Self.equalsASCIIIgnoreCase(p0, "in srgb") else { return nil }
        guard let (a, p) = colorStop(p1), let (b, q) = colorStop(p2) else { return nil }
        var wa = p, wb = q
        switch (wa, wb) {
        case (nil, nil): wa = 0.5; wb = 0.5
        case (let x?, nil): wb = 1 - x
        case (nil, let y?): wa = 1 - y
        default: break
        }
        let total = (wa ?? 0) + (wb ?? 0)
        guard total > 0 else { return nil }
        let fa = (wa ?? 0) / total, fb = (wb ?? 0) / total
        return SVGColor(
            red: a.red * fa + b.red * fb,
            green: a.green * fa + b.green * fb,
            blue: a.blue * fa + b.blue * fb
        ).hex
    }

    /// A colour with an optional percentage (`#fff 20%`).
    private func colorStop(_ text: Substring) -> (SVGColor, Double?)? {
        let utf8 = text.utf8
        var i = utf8.startIndex
        while i < utf8.endIndex && utf8[i] == 0x20 { utf8.formIndex(after: &i) }
        guard i < utf8.endIndex else { return nil }
        let firstStart = i
        while i < utf8.endIndex && utf8[i] != 0x20 { utf8.formIndex(after: &i) }
        guard let color = SVGColor(cssSlice: text[firstStart..<i]) else { return nil }
        while i < utf8.endIndex && utf8[i] == 0x20 { utf8.formIndex(after: &i) }
        var weight: Double?
        if i < utf8.endIndex {
            let secondStart = i
            while i < utf8.endIndex && utf8[i] != 0x20 { utf8.formIndex(after: &i) }
            let second = text[secondStart..<i]
            if second.utf8.last == 0x25 {
                let numSlice = second[..<second.utf8.index(before: second.endIndex)]
                weight = Double(numSlice).map { $0 / 100 }
            }
        }
        return (color, weight)
    }

    private static func splitTwoOutsideParens(_ text: Substring, on separator: UInt8) -> (Substring, Substring?) {
        let utf8 = text.utf8
        var depth = 0
        var i = utf8.startIndex
        while i < utf8.endIndex {
            let b = utf8[i]
            if b == 0x28 { depth += 1 }
            else if b == 0x29 { depth -= 1 }
            else if b == separator && depth == 0 {
                return (text[..<i], text[utf8.index(after: i)...])
            }
            utf8.formIndex(after: &i)
        }
        return (text, nil)
    }

    private static func forEachSplitOutsideParens(_ text: Substring, on separator: UInt8, _ body: (Substring) -> Void) {
        let utf8 = text.utf8
        var depth = 0
        var pieceStart = utf8.startIndex
        var i = utf8.startIndex
        while i < utf8.endIndex {
            let b = utf8[i]
            if b == 0x28 { depth += 1 }
            else if b == 0x29 { depth -= 1 }
            else if b == separator && depth == 0 {
                body(text[pieceStart..<i])
                pieceStart = utf8.index(after: i)
            }
            utf8.formIndex(after: &i)
        }
        body(text[pieceStart..<utf8.endIndex])
    }

    private static func trimSpaces(_ slice: Substring) -> Substring {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return Substring(slice.trimmingCharacters(in: .whitespaces)) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 { end = prev }
            else if b >= 0x80 { return Substring(slice[start..<end].trimmingCharacters(in: .whitespaces)) }
            else { break }
        }
        return slice[start..<end]
    }

    private static func equalsASCIIIgnoreCase(_ slice: Substring, _ lowerLiteral: StaticString) -> Bool {
        let utf8 = slice.utf8
        guard utf8.count == lowerLiteral.utf8CodeUnitCount else { return false }
        return lowerLiteral.withUTF8Buffer { nb in
            var i = utf8.startIndex
            var k = 0
            while k < nb.count {
                let b = utf8[i]
                let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lowered != nb[k] { return false }
                utf8.formIndex(after: &i)
                k += 1
            }
            return true
        }
    }

    private static func isCSSSizing(_ name: Substring) -> Bool {
        switch name.utf8.count {
        case 5: equalsASCIIIgnoreCase(name, "width")
        case 6: equalsASCIIIgnoreCase(name, "height")
        case 9: equalsASCIIIgnoreCase(name, "max-width") || equalsASCIIIgnoreCase(name, "min-width")
        case 10: equalsASCIIIgnoreCase(name, "max-height") || equalsASCIIIgnoreCase(name, "min-height")
        default: false
        }
    }
}
