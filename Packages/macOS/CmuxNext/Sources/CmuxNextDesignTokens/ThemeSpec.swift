import Foundation

/// A Ghostty theme spec as the `theme` config key takes it: one theme name
/// (`Nord`) or a light/dark pair (`light:Rose Pine Dawn,dark:Rose Pine`).
/// Rooms, workspaces and terminals store it as text; the App resolves it to
/// colors the same way the Ghostty config resolves `theme`.
public nonisolated struct ThemeSpec: Hashable, Sendable, CustomStringConvertible {
    /// The spec as written (trimmed).
    public let raw: String
    /// Theme name used while the system appearance is light.
    public let light: String
    /// Theme name used while the system appearance is dark.
    public let dark: String

    /// Longest accepted spec; longer text is refused.
    public static let maximumLength = 200

    /// Parses `raw`. Nil for empty text, text over `maximumLength`, a part
    /// with an unknown prefix, or characters that could start another
    /// config line (control characters, `#`, `=`, `"`).
    public init?(_ raw: String) {
        let trimmed = Self.trimSpaces(raw)
        guard !trimmed.isEmpty else { return nil }
        var hasNonASCII = false
        for b in trimmed.utf8 {
            if b < 0x20 || b == 0x7F || b == 0x23 || b == 0x3D || b == 0x22 { return nil }
            if b >= 0x80 { hasNonASCII = true }
        }
        if hasNonASCII {
            guard trimmed.count <= Self.maximumLength,
                  trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        } else if trimmed.utf8.count > Self.maximumLength {
            return nil
        }

        var light: String?
        var dark: String?
        var plain: String?
        let utf8 = trimmed.utf8
        var partStart = utf8.startIndex
        var remaining = utf8.count + 1
        while remaining > 0 {
            remaining -= 1
            var comma = partStart
            while comma < utf8.endIndex && utf8[comma] != 0x2C { utf8.formIndex(after: &comma) }
            let part = Self.trimSpaces(trimmed[partStart..<comma])
            guard !part.isEmpty else { return nil }
            if let name = Self.value(of: part, prefixBytes: (0x6C, 0x69, 0x67, 0x68, 0x74, 0x3A)) {
                light = name
            } else if let name = Self.value(of: part, prefix5Bytes: (0x64, 0x61, 0x72, 0x6B, 0x3A)) {
                dark = name
            } else if plain == nil, !part.utf8.contains(0x3A) {
                plain = String(part)
            } else {
                return nil
            }
            if comma == utf8.endIndex { break }
            partStart = utf8.index(after: comma)
        }
        guard let resolvedLight = light ?? dark ?? plain, let resolvedDark = dark ?? light ?? plain else { return nil }
        self.raw = trimmed
        self.light = resolvedLight
        self.dark = resolvedDark
    }

    /// Whether the spec is written as a light/dark pair (`light:` or `dark:`), even one whose two
    /// sides name the same theme.
    public var isPair: Bool {
        let bytes = Array(raw.utf8)
        let n = bytes.count
        guard n >= 5 else { return false }
        var i = 0
        while i + 4 < n {
            let b0 = bytes[i] | 0x20
            if b0 == 0x64 && (bytes[i + 1] | 0x20) == 0x61 && (bytes[i + 2] | 0x20) == 0x72
                && (bytes[i + 3] | 0x20) == 0x6B && bytes[i + 4] == 0x3A {
                return true
            }
            if b0 == 0x6C && i + 5 < n && (bytes[i + 1] | 0x20) == 0x69 && (bytes[i + 2] | 0x20) == 0x67
                && (bytes[i + 3] | 0x20) == 0x68 && (bytes[i + 4] | 0x20) == 0x74 && bytes[i + 5] == 0x3A {
                return true
            }
            i += 1
        }
        return false
    }

    /// The theme name for the current system appearance.
    public func name(isDark: Bool) -> String { isDark ? dark : light }

    public var description: String { raw }

    private static func trimSpaces(_ text: String) -> String {
        let slice = trimSpaces(Substring(text))
        return slice.startIndex == text.startIndex && slice.endIndex == text.endIndex ? text : String(slice)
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

    private static func value(of text: Substring, prefixBytes p: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)) -> String? {
        let utf8 = text.utf8
        guard utf8.count >= 6 else { return nil }
        var i = utf8.startIndex
        guard (utf8[i] | 0x20) == p.0 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.1 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.2 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.3 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.4 else { return nil }; utf8.formIndex(after: &i)
        guard utf8[i] == p.5 else { return nil }; utf8.formIndex(after: &i)
        let name = trimSpaces(text[i...])
        return name.isEmpty ? nil : String(name)
    }

    private static func value(of text: Substring, prefix5Bytes p: (UInt8, UInt8, UInt8, UInt8, UInt8)) -> String? {
        let utf8 = text.utf8
        guard utf8.count >= 5 else { return nil }
        var i = utf8.startIndex
        guard (utf8[i] | 0x20) == p.0 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.1 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.2 else { return nil }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == p.3 else { return nil }; utf8.formIndex(after: &i)
        guard utf8[i] == p.4 else { return nil }; utf8.formIndex(after: &i)
        let name = trimSpaces(text[i...])
        return name.isEmpty ? nil : String(name)
    }
}
