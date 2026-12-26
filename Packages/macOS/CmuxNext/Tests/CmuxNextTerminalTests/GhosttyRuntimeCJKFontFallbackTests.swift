@testable import CmuxNextTerminal
import CoreText
import Foundation
import GhosttyNextKit
import Testing

@MainActor @Suite(.serialized) struct GhosttyRuntimeCJKFontFallbackTests {
    @Test func localeMappingCoversChineseJapaneseRespectsScriptAndExcludesHangul() {
        let zhCN = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-Hans-CN", "en-US"])
        #expect(zhCN.map(\.range) == GhosttyRuntime.cjkSharedRanges)
        #expect(zhCN.allSatisfy { $0.family == "PingFang SC" })
        // Halfwidth Katakana and Halfwidth Hangul must not be mapped for Chinese-only locales.
        #expect(!zhCN.contains { $0.range == "U+FF61-U+FF9F" })
        #expect(!zhCN.contains { $0.range.contains("FFA") || $0.range == "U+FF00-U+FFEF" })

        // Script subtag wins over region (zh-Hans-HK -> Simplified Chinese),
        // and BCP-47 extensions after a singleton (`-u-`) are ignored.
        let zhHansHK = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-Hans-HK"])
        #expect(zhHansHK.allSatisfy { $0.family == "PingFang SC" })

        let zhWithExtension = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-Hans-CN-u-nu-hant"])
        #expect(zhWithExtension.allSatisfy { $0.family == "PingFang SC" })

        let zhHantTW = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-Hant-TW"])
        #expect(zhHantTW.allSatisfy { $0.family == "PingFang TC" })

        let zhHK = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-HK"])
        #expect(zhHK.allSatisfy { $0.family == "PingFang TC" })

        let jaJP = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["ja-JP", "en-US"])
        #expect(jaJP.map(\.range) == GhosttyRuntime.cjkSharedRanges + GhosttyRuntime.cjkJapaneseRanges)
        #expect(jaJP.allSatisfy { $0.family == "Hiragino Sans" })
        #expect(jaJP.contains { $0.range == "U+FF61-U+FF9F" && $0.family == "Hiragino Sans" })
        #expect(!jaJP.contains { $0.range.contains("FFA") || $0.range == "U+FF00-U+FFEF" })

        // Multi-language preference: Chinese owns shared Han/fullwidth ranges,
        // while Japanese still owns fullwidth and halfwidth kana (`U+FF61-U+FF9F`).
        let zhThenJa = GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["zh-Hans-US", "ja-JP"])
        #expect(zhThenJa.prefix(GhosttyRuntime.cjkSharedRanges.count).allSatisfy { $0.family == "PingFang SC" })
        #expect(zhThenJa.suffix(GhosttyRuntime.cjkJapaneseRanges.count).allSatisfy { $0.family == "Hiragino Sans" })
        #expect(zhThenJa.contains { $0.range == "U+FF61-U+FF9F" && $0.family == "Hiragino Sans" })

        #expect(GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["ko-KR"]).isEmpty)
        #expect(GhosttyRuntime.cjkFallbackMappings(preferredLanguages: ["en-US", "ru-RU"]).isEmpty)
        #expect(GhosttyRuntime.cjkFallbackMappings(preferredLanguages: []).isEmpty)
    }

    @Test func embeddedDefaultAndSingleLatinFontEmitExpectedCodepointMaps() {
        var probeCount = 0
        let defaultLines = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-Hans-US", "ru-US", "en-US"],
            userSummary: .init(),
            overrideFamily: nil,
            rangeCoverageProbe: { _, _ in
                probeCount += 1
                return false
            },
            resolveFamily: { $0 }
        )
        // Embedded JetBrains Mono needs no CoreText coverage probe.
        #expect(probeCount == 0)
        #expect(defaultLines == [
            "font-codepoint-map = U+3000-U+303F=PingFang SC",
            "font-codepoint-map = U+3400-U+4DBF=PingFang SC",
            "font-codepoint-map = U+4E00-U+9FFF=PingFang SC",
            "font-codepoint-map = U+F900-U+FAFF=PingFang SC",
            "font-codepoint-map = U+FF01-U+FF60=PingFang SC",
            "font-codepoint-map = U+FFE0-U+FFE6=PingFang SC",
        ])

        let overrideLines = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["ja-JP"],
            userSummary: .init(families: ["Iosevka"], hasCodepointMap: false),
            overrideFamily: "Menlo",
            rangeCoverageProbe: { _, _ in false },
            resolveFamily: { $0 == "Hiragino Sans" ? "Hiragino Sans W3" : $0 }
        )
        #expect(overrideLines.count == GhosttyRuntime.cjkSharedRanges.count + GhosttyRuntime.cjkJapaneseRanges.count)
        #expect(overrideLines.allSatisfy { $0.hasSuffix("=Hiragino Sans W3") })
    }

    @Test func explicitUserOverridesCoveredFontsAndUnresolvedFamiliesSkipInjection() {
        let withUserMap = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(families: [], hasCodepointMap: true),
            rangeCoverageProbe: { _, _ in false },
            resolveFamily: { $0 }
        )
        #expect(withUserMap.isEmpty)

        let withExplicitChain = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(families: ["Menlo", "PingFang SC"], hasCodepointMap: false),
            overrideFamily: "Iosevka",
            rangeCoverageProbe: { _, _ in false },
            resolveFamily: { $0 }
        )
        #expect(withExplicitChain.isEmpty)

        // Partial coverage drops only ranges already covered by the configured font.
        let partial = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(families: ["CustomMono"], hasCodepointMap: false),
            rangeCoverageProbe: { _, range in range == "U+4E00-U+9FFF" },
            resolveFamily: { $0 }
        )
        #expect(partial.count == GhosttyRuntime.cjkSharedRanges.count - 1)
        #expect(!partial.contains { $0.contains("U+4E00-U+9FFF") })

        // Unresolved primary font fails closed rather than overriding unknown CJK coverage.
        let unresolved = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(families: ["Nonexistent Font Family"], hasCodepointMap: false),
            rangeCoverageProbe: { _, _ in nil },
            resolveFamily: { $0 }
        )
        #expect(unresolved.isEmpty)

        // When cmux.json sets a font, an installed optional known fallback (e.g. Noto Sans Mono CJK JP)
        // skips covered ranges, while an uninstalled optional fallback does not fail closed.
        let withInstalledOptionalCJK = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(),
            overrideFamily: "Menlo",
            rangeCoverageProbe: { family, _ in
                if family == "Noto Sans Mono CJK JP" { return true }
                if family == "Menlo" { return false }
                return nil
            },
            resolveFamily: { $0 }
        )
        #expect(withInstalledOptionalCJK.isEmpty)

        let withoutInstalledOptionalCJK = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["zh-CN"],
            userSummary: .init(),
            overrideFamily: "Menlo",
            rangeCoverageProbe: { family, _ in
                family == "Menlo" ? false : nil
            },
            resolveFamily: { $0 }
        )
        #expect(withoutInstalledOptionalCJK.count == GhosttyRuntime.cjkSharedRanges.count)

        // Non-CJK locale does zero probing or family resolution.
        var nonCJKProbeCalls = 0
        var nonCJKResolveCalls = 0
        let nonCJK = GhosttyRuntime.cjkFallbackLines(
            preferredLanguages: ["en-US"],
            userSummary: .init(families: ["Menlo"], hasCodepointMap: false),
            rangeCoverageProbe: { _, _ in
                nonCJKProbeCalls += 1
                return false
            },
            resolveFamily: {
                nonCJKResolveCalls += 1
                return $0
            }
        )
        #expect(nonCJK.isEmpty)
        #expect(nonCJKProbeCalls == 0)
        #expect(nonCJKResolveCalls == 0)
    }

    @Test func coreTextProbeAndHiraginoRegularResolutionWorkOnMacOS() {
        #expect(GhosttyRuntime.defaultCJKRangeCoverage(family: "PingFang SC", range: "U+4E00-U+9FFF") == true)
        #expect(GhosttyRuntime.defaultCJKRangeCoverage(family: "PingFang SC", range: "U+3000-U+303F") == true)
        #expect(GhosttyRuntime.defaultCJKRangeCoverage(family: "PingFang SC", range: "U+FF01-U+FF60") == true)
        #expect(GhosttyRuntime.defaultCJKRangeCoverage(family: "Menlo", range: "U+4E00-U+9FFF") == false)
        #expect(GhosttyRuntime.defaultCJKRangeCoverage(family: "CmuxNonexistentFontXYZ", range: "U+4E00-U+9FFF") == nil)

        // On macOS, Hiragino Sans must resolve to an explicit non-W0 regular face
        // (such as "Hiragino Sans W3"), not fall back to the bare family name.
        let resolvedHiragino = GhosttyRuntime.resolvedCJKFallbackFamily("Hiragino Sans")
        #expect(resolvedHiragino != "Hiragino Sans")
        #expect(resolvedHiragino.hasPrefix("Hiragino Sans"))
        #expect(!resolvedHiragino.hasSuffix("W0"))
        let resolvedFont = CTFontCreateWithName(resolvedHiragino as CFString, 12, nil)
        let resolvedPS = CTFontCopyPostScriptName(resolvedFont) as String
        #expect(resolvedPS.contains("HiraginoSans"))
        #expect(!resolvedPS.hasSuffix("W0"))
    }

    @Test func loadConfigWiresCJKFallbackAndRespectsUserOverrides() throws {
        _ = GhosttyRuntime.shared
        let priorOverride = GhosttyRuntime.fontOverride
        defer { GhosttyRuntime.fontOverride = priorOverride }

        let directory = FileManager.default.temporaryDirectory.appending(path: "cjk-load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func runLoad(
            name: String,
            content: String,
            languages: [String],
            overrideFamily: String? = nil
        ) throws -> (injected: [String], diagnostics: [String]) {
            GhosttyRuntime.fontOverride = .init(family: overrideFamily)
            let file = directory.appending(path: name)
            try content.write(to: file, atomically: true, encoding: .utf8)
            var diagnostics: [String] = []
            var opacity: Double = 1
            var captured: [String] = []
            let config = try #require(
                GhosttyRuntime.loadConfig(
                    diagnostics: &diagnostics,
                    opacity: &opacity,
                    configFile: file.path,
                    preferredLanguages: languages,
                    onLoadedCJKLine: { captured.append($0) }
                )
            )
            defer { ghostty_config_free(config) }
            return (captured, diagnostics)
        }

        // Default embedded font on zh-Hans injects all 6 shared PingFang SC ranges.
        let zhDefault = try runLoad(name: "default-zh", content: "font-size = 13\n", languages: ["zh-Hans-CN"])
        #expect(zhDefault.diagnostics.isEmpty)
        #expect(zhDefault.injected.count == GhosttyRuntime.cjkSharedRanges.count)
        #expect(zhDefault.injected.allSatisfy { $0.hasSuffix("=PingFang SC") })

        // Empty reset clears prior user map so ja-JP injects shared + kana ranges with regular Hiragino.
        let jaReset = try runLoad(
            name: "reset-ja",
            content: "font-codepoint-map = U+4E00-U+9FFF=PingFang SC\nfont-codepoint-map = \"\"\n",
            languages: ["ja-JP"]
        )
        #expect(jaReset.diagnostics.isEmpty)
        #expect(jaReset.injected.count == GhosttyRuntime.cjkSharedRanges.count + GhosttyRuntime.cjkJapaneseRanges.count)
        #expect(jaReset.injected.contains { $0.contains("U+FF61-U+FF9F=") })
        #expect(jaReset.injected.allSatisfy { !$0.hasSuffix("=Hiragino Sans") && !$0.hasSuffix("W0") })

        // Active user font-codepoint-map suppresses auto-injection.
        let userMap = try runLoad(
            name: "quoted-user-map",
            content: "font-codepoint-map = \"U+4E00-U+9FFF=PingFang SC\"\n",
            languages: ["zh-Hans-CN"]
        )
        #expect(userMap.diagnostics.isEmpty)
        #expect(userMap.injected.isEmpty)

        // cmux.json CJK-capable override suppresses injection; non-CJK locale skips injection.
        let pingFangOverride = try runLoad(
            name: "override-pingfang",
            content: "font-size = 13\n",
            languages: ["zh-Hans-CN"],
            overrideFamily: "PingFang SC"
        )
        #expect(pingFangOverride.diagnostics.isEmpty)
        #expect(pingFangOverride.injected.isEmpty)

        let nonCJK = try runLoad(name: "non-cjk", content: "font-size = 13\n", languages: ["en-US"])
        #expect(nonCJK.diagnostics.isEmpty)
        #expect(nonCJK.injected.isEmpty)
    }
}
