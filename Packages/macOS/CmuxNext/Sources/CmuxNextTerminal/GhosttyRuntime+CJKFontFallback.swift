import CoreText
import Foundation

/// Locale-matched CJK `font-codepoint-map` fallback for Ghostty on macOS.
///
/// Without explicit CJK mappings, Ghostty's CoreText fallback can mix serif
/// and sans-serif faces across shared vs. script-specific Han characters and
/// displace CJK punctuation (`。`, `、`). Injecting locale-appropriate system
/// fonts only when the user has not configured `font-codepoint-map`, has no
/// explicit multi-family fallback chain, and the effective primary font does
/// not already cover those ranges restores classic cmux's CJK rendering while
/// adding zero I/O or CoreText work for non-CJK locales.
extension GhosttyRuntime {
    nonisolated struct CJKCodepointMapping: Equatable, Sendable {
        let range: String
        let family: String
    }

    /// Unicode ranges shared across Chinese and Japanese terminals.
    /// Fullwidth ASCII/punctuation (`U+FF01-U+FF60`) and fullwidth currency/symbol
    /// variants (`U+FFE0-U+FFE6`) are listed explicitly rather than `U+FF00-U+FFEF`
    /// so halfwidth Katakana (`U+FF61-U+FF9F`) stays Japanese-only and halfwidth
    /// Hangul (`U+FFA0-U+FFDF`) is left unmapped.
    nonisolated static let cjkSharedRanges = [
        "U+3000-U+303F", // CJK Symbols and Punctuation
        "U+3400-U+4DBF", // CJK Unified Ideographs Extension A
        "U+4E00-U+9FFF", // CJK Unified Ideographs
        "U+F900-U+FAFF", // CJK Compatibility Ideographs
        "U+FF01-U+FF60", // Fullwidth ASCII and punctuation
        "U+FFE0-U+FFE6", // Fullwidth currency and symbol variants
    ]

    /// Unicode ranges specific to Japanese kana (fullwidth and halfwidth).
    nonisolated static let cjkJapaneseRanges = [
        "U+3040-U+309F", // Hiragana
        "U+30A0-U+30FF", // Katakana
        "U+FF61-U+FF9F", // Halfwidth CJK punctuation and Katakana
    ]

    /// Representative BMP scalars probed against a configured primary font
    /// to detect whether it already covers a CJK range. All sample scalars in
    /// a range must be present for that range to be considered covered, so a
    /// Latin font containing an isolated symbol does not suppress fallback for
    /// the entire block.
    private nonisolated static let cjkCoverageSampleScalarsByRange: [String: [UniChar]] = [
        "U+3000-U+303F": [0x3001, 0x3002, 0x300C], // 、 。 「
        "U+3400-U+4DBF": [0x3400],
        "U+4E00-U+9FFF": [0x4E00, 0x4E2D, 0x65E5, 0x6C34], // 一 中 日 水
        "U+F900-U+FAFF": [0xF900],
        "U+FF01-U+FF60": [0xFF0C, 0xFF10, 0xFF21], // ， ０ Ａ
        "U+FFE0-U+FFE6": [0xFFE5], // ￥
        "U+3040-U+309F": [0x3042, 0x3093], // あ ん
        "U+30A0-U+30FF": [0x30A2, 0x30F3], // ア ン
        "U+FF61-U+FF9F": [0xFF66, 0xFF71], // ｦ ｱ
    ]

    /// Lazily resolves Hiragino Sans to its regular-weight face once per
    /// process so Ghostty does not select ultra-light W0 by family name.
    /// Never touched for non-Japanese locales.
    private nonisolated static let hiraginoSansRegularFace = resolveRegularWeightFace(named: "Hiragino Sans")

    /// Maps system preferred languages to ordered CJK `(range, family)` pairs.
    /// Korean is intentionally excluded because Hangul canonical composition
    /// should not be forced through `font-codepoint-map`.
    nonisolated static func cjkFallbackMappings(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [CJKCodepointMapping] {
        var mappings: [CJKCodepointMapping] = []
        var coveredShared = false
        var coveredJapanese = false

        for language in preferredLanguages {
            guard let target = cjkLanguageTarget(for: language) else { continue }
            if !coveredShared {
                mappings += cjkSharedRanges.map { CJKCodepointMapping(range: $0, family: target.family) }
                coveredShared = true
            }
            if target.includesJapaneseKana, !coveredJapanese {
                mappings += cjkJapaneseRanges.map { CJKCodepointMapping(range: $0, family: target.family) }
                coveredJapanese = true
            }
            if coveredShared, coveredJapanese { break }
        }

        return mappings
    }

    /// Computes Ghostty `font-codepoint-map` lines to inject for the given
    /// preferred languages, user Ghostty config summary, and `cmux.json` font
    /// override.
    ///
    /// - Parameter rangeCoverageProbe: Returns `true` when `family` covers
    ///   `range`, `false` when it is resolved but lacks glyphs for `range`, or
    ///   `nil` when `family` cannot be resolved (fail closed to avoid
    ///   overriding an unknown font that may include CJK glyphs).
    nonisolated static func cjkFallbackLines(
        preferredLanguages: [String] = Locale.preferredLanguages,
        userSummary: GhosttyConfigFontFamily.Summary,
        overrideFamily: String? = nil,
        rangeCoverageProbe: ((String, String) -> Bool?)? = nil,
        resolveFamily: ((String) -> String)? = nil
    ) -> [String] {
        let mappings = cjkFallbackMappings(preferredLanguages: preferredLanguages)
        return cjkFallbackLines(
            mappings: mappings,
            userSummary: userSummary,
            overrideFamily: overrideFamily,
            rangeCoverageProbe: rangeCoverageProbe,
            resolveFamily: resolveFamily
        )
    }

    nonisolated static func cjkFallbackLines(
        mappings: [CJKCodepointMapping],
        userSummary: GhosttyConfigFontFamily.Summary,
        overrideFamily: String? = nil,
        rangeCoverageProbe: ((String, String) -> Bool?)? = nil,
        resolveFamily: ((String) -> String)? = nil
    ) -> [String] {
        guard !mappings.isEmpty else { return [] }
        // Respect explicit user codepoint maps and multi-family fallback chains.
        guard !userSummary.hasCodepointMap, userSummary.families.count <= 1 else { return [] }

        var remaining = mappings
        let effectiveFamilies = deduplicatedEffectiveFamilies(
            overrideFamily: overrideFamily,
            configuredFamilies: userSummary.families
        )

        if !effectiveFamilies.isEmpty {
            let probe = rangeCoverageProbe ?? makeDefaultCJKRangeCoverageProbe()
            for family in effectiveFamilies {
                var uncovered: [CJKCodepointMapping] = []
                uncovered.reserveCapacity(remaining.count)
                for mapping in remaining {
                    guard let covered = probe(family, mapping.range) else {
                        // Fail closed when a user-configured family cannot be resolved.
                        return []
                    }
                    if !covered {
                        uncovered.append(mapping)
                    }
                }
                remaining = uncovered
                if remaining.isEmpty { return [] }
            }

            // When cmux.json sets a font family, `fontOverrideLines` appends optional
            // `knownFallbackFamilies` (such as Noto Sans Mono CJK JP). Respect any of
            // those that are actually installed and cover a range, without failing
            // closed when an optional face is not installed.
            if quotedFamily(overrideFamily) != nil {
                for family in knownFallbackFamilies {
                    var uncovered: [CJKCodepointMapping] = []
                    uncovered.reserveCapacity(remaining.count)
                    for mapping in remaining {
                        if probe(family, mapping.range) != true {
                            uncovered.append(mapping)
                        }
                    }
                    remaining = uncovered
                    if remaining.isEmpty { return [] }
                }
            }
        }

        let resolver = resolveFamily ?? resolvedCJKFallbackFamily(_:)
        var resolvedCache: [String: String] = [:]
        return remaining.compactMap { mapping in
            let resolved: String
            if let cached = resolvedCache[mapping.family] {
                resolved = cached
            } else {
                let candidate = resolver(mapping.family)
                resolvedCache[mapping.family] = candidate
                resolved = candidate
            }
            guard let safeFamily = quotedFamily(resolved) else { return nil }
            return "font-codepoint-map = \(mapping.range)=\(safeFamily)"
        }
    }

    // MARK: - Helpers

    private nonisolated static func cjkLanguageTarget(
        for language: String
    ) -> (family: String, includesJapaneseKana: Bool)? {
        let subtags = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split { $0 == "-" || $0 == "_" }
            .map(String.init)
        guard let primary = subtags.first else { return nil }

        if primary == "ja" {
            return ("Hiragino Sans", true)
        }
        guard primary == "zh" else { return nil }

        // Parse only BCP-47 script/region subtags before any singleton extension (`-u-`, `-x-`, etc.).
        // Script subtag takes precedence over region (e.g. zh-Hans-HK -> SC).
        var script: String?
        var region: String?
        for subtag in subtags.dropFirst() {
            if subtag.count == 1 { break }
            if script == nil, subtag.count == 4 {
                script = subtag
            } else if region == nil, subtag.count == 2 || subtag.count == 3 {
                region = subtag
            }
        }
        if script == "hant" {
            return ("PingFang TC", false)
        }
        if script == "hans" {
            return ("PingFang SC", false)
        }
        if region == "tw" || region == "hk" || region == "mo" {
            return ("PingFang TC", false)
        }
        return ("PingFang SC", false)
    }

    private nonisolated static func deduplicatedEffectiveFamilies(
        overrideFamily: String?,
        configuredFamilies: [String]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        if let cleanOverride = quotedFamily(overrideFamily) {
            seen.insert(cleanOverride.lowercased())
            result.append(cleanOverride)
        }
        for configured in configuredFamilies {
            let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private nonisolated static func makeDefaultCJKRangeCoverageProbe() -> (String, String) -> Bool? {
        var fontCache: [String: CTFont?] = [:]
        return { family, range in
            let key = normalizedFontName(family)
            let resolvedFont: CTFont?
            if let cached = fontCache[key] {
                resolvedFont = cached
            } else {
                let loaded = resolvedConfiguredFont(named: family, size: 12)
                fontCache[key] = loaded
                resolvedFont = loaded
            }
            guard let font = resolvedFont else { return nil }
            return fontCoversCJKRange(font, range: range)
        }
    }

    nonisolated static func defaultCJKRangeCoverage(family: String, range: String) -> Bool? {
        guard let font = resolvedConfiguredFont(named: family, size: 12) else { return nil }
        return fontCoversCJKRange(font, range: range)
    }

    private nonisolated static func fontCoversCJKRange(_ font: CTFont, range: String) -> Bool {
        guard let scalars = cjkCoverageSampleScalarsByRange[range], !scalars.isEmpty else { return false }
        var characters = scalars
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        let allMapped = CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count)
        return allMapped && glyphs.allSatisfy { $0 != 0 }
    }

    private nonisolated static func resolvedConfiguredFont(named name: String, size: CGFloat) -> CTFont? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let font = CTFontCreateWithName(trimmed as CFString, size, nil)
        let requested = normalizedFontName(trimmed)
        let resolvedNames = [
            kCTFontFamilyNameKey,
            kCTFontFullNameKey,
            kCTFontPostScriptNameKey,
        ].compactMap { CTFontCopyName(font, $0) as String? }
        guard resolvedNames.contains(where: { normalizedFontName($0) == requested }) else {
            return nil
        }
        return font
    }

    nonisolated static func resolvedCJKFallbackFamily(_ family: String) -> String {
        if family == "Hiragino Sans" {
            return hiraginoSansRegularFace
        }
        return family
    }

    private nonisolated static func resolveRegularWeightFace(named family: String) -> String {
        guard let regularFont = discoveredFont(named: family, size: 12, weightTrait: 0.0) else {
            return family
        }
        let expectedFull = normalizedFontName(CTFontCopyFullName(regularFont) as String)
        let expectedPS = normalizedFontName(CTFontCopyPostScriptName(regularFont) as String)
        let candidates = [
            CTFontCopyName(regularFont, kCTFontFullNameKey) as String?,
            CTFontCopyName(regularFont, kCTFontPostScriptNameKey) as String?,
        ].compactMap { $0 }

        for candidate in candidates {
            guard let verified = discoveredFont(named: candidate, size: 12, weightTrait: nil) else { continue }
            let verifiedNames = [
                kCTFontFamilyNameKey,
                kCTFontFullNameKey,
                kCTFontPostScriptNameKey,
            ].compactMap { CTFontCopyName(verified, $0) as String? }
            let matchesRegular = verifiedNames.contains {
                let normalized = normalizedFontName($0)
                return normalized == expectedFull || normalized == expectedPS
            }
            if matchesRegular {
                return candidate
            }
        }
        return family
    }

    private nonisolated static func discoveredFont(
        named name: String,
        size: CGFloat,
        weightTrait: CGFloat?
    ) -> CTFont? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: trimmed,
            kCTFontSizeAttribute: size,
        ]
        if let weightTrait {
            attributes[kCTFontTraitsAttribute] = [
                kCTFontWeightTrait: weightTrait,
            ] as CFDictionary
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let collection = CTFontCollectionCreateWithFontDescriptors([descriptor] as CFArray, nil)
        guard let match = (CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor])?.first else {
            return nil
        }
        return CTFontCreateWithFontDescriptor(match, size, nil)
    }

    private nonisolated static func normalizedFontName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
