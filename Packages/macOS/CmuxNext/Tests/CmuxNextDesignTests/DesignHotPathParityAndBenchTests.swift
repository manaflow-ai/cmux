@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxTheme
import Foundation
import Testing

/// Exhaustive behavioral parity and Release microbenchmark suite for
/// runtime hot-path optimizations in `CmuxNextDesign`.
@Suite struct DesignHotPathParityAndBenchTests {
    // MARK: - Reference Implementations (exact pre-optimization logic)

    private static func refCSS(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> Int { Int((value * 255).rounded()) }
        return "rgba(\(channel(color.red)), \(channel(color.green)), \(channel(color.blue)), \(WebTheme.cssAlpha(color.alpha)))"
    }

    private static func refFixed3(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func refAppFontStack(_ family: String?) -> String {
        guard let name = family?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
              !name.contains(where: { $0 == "\"" || $0.isNewline || $0 == "<" }) else { return "" }
        return "\"\(name.replacingOccurrences(of: "\\", with: "\\\\"))\", \(WebTheme.systemUIStack)"
    }

    private static func refPayloadJSON(_ theme: WebTheme) -> String {
        var object: [String: Any] = [
            "variables": theme.variables, "colorScheme": theme.colorScheme, "scrollers": theme.scrollers,
            "terminal": theme.terminal.json, "transition": theme.transition, "statusIndicators": theme.statusIndicators,
            "workingLook": theme.workingLook, "motion": theme.motion, "glass": theme.glass,
            "glassLevels": theme.glassLevels, "fontSmoothing": theme.fontSmoothing, "appFont": theme.appFont,
        ]
        if !theme.decorations.isEmpty { object["decorations"] = theme.decorations }
        if !theme.slots.isEmpty { object["slots"] = theme.slots }
        if theme.wallpaperLight { object["wallpaperLight"] = true }
        if !theme.experiments.isEmpty { object["experiments"] = theme.experiments }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    private static func refThemeSwatchStrip(_ text: String) -> [ThemeRGB] {
        var background: ThemeRGB?
        var foreground: ThemeRGB?
        var palette: [Int: ThemeRGB] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch parts[0].trimmingCharacters(in: .whitespaces) {
            case "background": background = ThemeRGB(cssHex: value)
            case "foreground": foreground = ThemeRGB(cssHex: value)
            case "palette":
                let entry = value.split(separator: "=", maxSplits: 1)
                guard entry.count == 2, let index = Int(entry[0].trimmingCharacters(in: .whitespaces)),
                      let color = ThemeRGB(cssHex: String(entry[1])) else { continue }
                palette[index] = color
            default: continue
            }
        }
        return [background].compactMap(\.self) + ThemeSwatch.paletteIndices.compactMap { palette[$0] } + [foreground].compactMap(\.self)
    }

    private static func refParseZoneTable(_ text: String) -> [String: BackdropLocation] {
        func angle(_ text: Substring, degreeDigits: Int) -> Double? {
            guard let sign = text.first, sign == "+" || sign == "-" else { return nil }
            let digits = Array(text.dropFirst())
            guard digits.count == degreeDigits + 2 || digits.count == degreeDigits + 4, digits.allSatisfy(\.isASCII),
                  let degrees = Double(String(digits[..<degreeDigits])),
                  let minutes = Double(String(digits[degreeDigits..<(degreeDigits + 2)])) else { return nil }
            let seconds = digits.count > degreeDigits + 2 ? Double(String(digits[(degreeDigits + 2)...])) ?? 0 : 0
            let value = degrees + minutes / 60 + seconds / 3_600
            return sign == "-" ? -value : value
        }
        func coords(_ text: String) -> BackdropLocation? {
            guard let split = text.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
            guard let lat = angle(text[..<split], degreeDigits: 2), let lon = angle(text[split...], degreeDigits: 3) else { return nil }
            return BackdropLocation(latitude: lat, longitude: lon)
        }
        var zones: [String: BackdropLocation] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, let location = coords(String(fields[1])) else { continue }
            zones[String(fields[2])] = location
        }
        return zones
    }

    private static func refLocationInit(_ text: String) -> BackdropLocation? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]),
              latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        return BackdropLocation(latitude: latitude, longitude: longitude)
    }

    private static func refVeil(for tokens: ThemeTokens) -> CGFloat {
        let pages = [tokens.windowBackground.withAlpha(1), ThemeRGB(red: 1, green: 1, blue: 1), ThemeRGB(red: 0, green: 0, blue: 0)]
        let surface = tokens.surfaceBackground.withAlpha(1)
        let primary = tokens.textPrimary.composited(over: surface)
        let secondary = tokens.textSecondary.composited(over: surface)
        let wants = (primary: min(4.5 + GlassMenuMaterial.contrastHeadroom, primary.contrast(with: surface) - 0.05),
                     secondary: min(3.0 + GlassMenuMaterial.contrastHeadroom, secondary.contrast(with: surface) - 0.05))
        var share = GlassMenuMaterial.veil
        while share < GlassMenuMaterial.maximumVeil {
            let grounds = pages.map { GlassMenuMaterial.glass(tokens, veil: share, over: $0) }
            if grounds.allSatisfy({ primary.contrast(with: $0) >= wants.primary && secondary.contrast(with: $0) >= wants.secondary }) {
                break
            }
            share = min(GlassMenuMaterial.maximumVeil, share + 0.02)
        }
        return share
    }

    private static func refWebClear(for tokens: ThemeTokens) -> Double {
        let material = TransientMaterial.standard
        let base = (tokens.isDark ? material.webTintDark : material.webTint) / 100
        let surface = tokens.surfaceBackground.withAlpha(1)
        let primary = tokens.textPrimary.withAlpha(1)
        let wants = min(4.5 + GlassMenuMaterial.contrastHeadroom, primary.contrast(with: surface) - 0.05)
        let floor = (1 - Double(GlassMenuMaterial.maximumVeil)) / (1 - Double(GlassMenuMaterial.veil))
        func reads(_ clear: Double) -> Bool {
            [ThemeRGB(red: 1, green: 1, blue: 1), ThemeRGB(red: 0, green: 0, blue: 0)].allSatisfy { page in
                let ground = surface.withAlpha(1 - (1 - base) * clear).composited(over: page)
                let secondary = primary.withAlpha(GlassMenuMaterial.webSecondaryInkShare).composited(over: ground)
                return primary.contrast(with: ground) >= wants && secondary.contrast(with: ground) >= 3 + GlassMenuMaterial.contrastHeadroom
            }
        }
        var clear = (1 - Double(refVeil(for: tokens))) / (1 - Double(GlassMenuMaterial.veil))
        while clear > floor, !reads(clear) { clear = max(floor, clear - 0.02) }
        return (clear * 1000).rounded() / 1000
    }

    private static func refWebSecondaryInk(for tokens: ThemeTokens) -> Double {
        let surface = tokens.surfaceBackground.withAlpha(1)
        let primary = tokens.textPrimary.withAlpha(1)
        let wants = min(4.5 + GlassMenuMaterial.contrastHeadroom, primary.contrast(with: surface) - 0.05)
        var share = GlassMenuMaterial.webSecondaryInkShare
        while share < 1, primary.withAlpha(share).composited(over: surface).contrast(with: surface) < wants {
            share = min(1, share + 0.02)
        }
        return (share * 100).rounded() / 100
    }

    private static func refGlyphInk(_ tokens: ThemeTokens, over fill: ThemeRGB? = nil, base: ThemeRGB? = nil) -> ThemeRGB {
        let ground = (base ?? tokens.sidebarBackground).withAlpha(1)
        let surface = fill?.composited(over: ground) ?? ground
        let states = [surface, tokens.hoverFill.composited(over: surface), tokens.pressedFill.composited(over: surface)]
        func worst(_ ink: ThemeRGB) -> Double { states.map { ink.contrast(with: $0) }.min() ?? 1 }
        let candidates = [tokens.textPrimary.composited(over: surface), ThemeRGB(hex: 0x1F1F1F), .white, .black]
        if let fit = candidates.first(where: { worst($0) >= ThemeTokens.minimumTextContrast }) { return fit }
        let best = candidates.max { worst($0) < worst($1) } ?? .white
        let hardest = states.min { best.contrast(with: $0) < best.contrast(with: $1) } ?? surface
        return ThemeTokens.readable(best, over: hardest, minimum: ThemeTokens.minimumTextContrast)
    }

    private static func refChip(_ tokens: ThemeTokens, _ color: ThemeRGB, inks: ChipInks) -> (fill: ThemeRGB, ink: ThemeRGB) {
        let poles = [ThemeRGB(hex: 0x1F1F1F), .white].sorted { $0.contrast(with: color.withAlpha(1)) > $1.contrast(with: color.withAlpha(1)) }
        let candidates = switch inks {
        case .theme: [tokens.textPrimary.composited(over: color.withAlpha(1)), ThemeRGB(hex: 0x1F1F1F), .white]
        case .onColor: poles
        }
        func states(_ bar: ThemeRGB) -> [ThemeRGB] {
            let hovered = tokens.hoverFill.composited(over: bar)
            let dropped = tokens.pressedFill.composited(over: bar)
            return [bar, hovered, dropped] + [bar, hovered, dropped].flatMap {
                [tokens.hoverFill.composited(over: $0), tokens.pressedFill.composited(over: $0)]
            }
        }
        func worst(_ ink: ThemeRGB, _ bar: ThemeRGB) -> Double { states(bar).map { ink.contrast(with: $0) }.min() ?? 1 }
        let bar = color.withAlpha(1)
        let ink = candidates.first { worst($0, bar) >= ThemeTokens.minimumTextContrast }
            ?? candidates.max { worst($0, bar) < worst($1, bar) } ?? .white
        let pole: ThemeRGB = ink.relativeLuminance > 0.5 ? .black : .white
        var fill = bar
        var step = 0.0
        while worst(ink, fill) < ThemeTokens.minimumTextContrast, step < 1 {
            step += 0.02
            fill = bar.mixed(toward: pole, step)
        }
        return (fill, ink)
    }

    private static func refProgressSamples(_ transition: ColorTransition, count: Int) -> [Double] {
        guard count > 1 else { return [1] }
        return (0..<count).map { $0 == count - 1 ? 1 : transition.progress(at: Double($0) / Double(count - 1)) }
    }

    private static func refVisible(_ color: ThemeRGB, over ground: ThemeRGB) -> ThemeRGB {
        let opaque = color.withAlpha(1)
        guard opaque.contrast(with: ground) < GroupBackground.minimumVisibleContrast else { return opaque }
        let lum = opaque.relativeLuminance, groundLum = ground.relativeLuminance
        let first: ThemeRGB = lum < groundLum ? .black : lum > groundLum ? .white : (groundLum < 0.18 ? .white : .black)
        for pole in [first, first == .black ? ThemeRGB.white : .black] {
            var step = 0.0
            var candidate = opaque
            while step < 1, candidate.contrast(with: ground) < GroupBackground.minimumVisibleContrast {
                step += 0.02
                candidate = opaque.mixed(toward: pole, step)
            }
            if candidate.contrast(with: ground) >= GroupBackground.minimumVisibleContrast { return candidate }
        }
        return opaque.contrast(with: .white) > opaque.contrast(with: .black) ? .white : .black
    }

    private static func refGlassFill(showing shown: ThemeRGB, over ground: ThemeRGB, opacity: Double) -> ThemeRGB {
        let pairs = [(shown.red, ground.red), (shown.green, ground.green), (shown.blue, ground.blue)]
        let needed = pairs.map { s, g -> Double in
            if s > g { return g < 1 ? (s - g) / (1 - g) : 1 }
            if s < g { return g > 0 ? (g - s) / g : 1 }
            return 0
        }.max() ?? 0
        let alpha = min(1, max(opacity, needed))
        func channel(_ s: Double, _ g: Double) -> Double { min(1, max(0, g + (s - g) / alpha)) }
        return ThemeRGB(red: channel(shown.red, ground.red), green: channel(shown.green, ground.green),
                        blue: channel(shown.blue, ground.blue), alpha: alpha)
    }

    private static func refOpaqueOverlayFill(_ tokens: ThemeTokens, lift: Double) -> ThemeRGB {
        let page = tokens.windowBackground.withAlpha(1)
        let text = tokens.textPrimary.withAlpha(1)
        guard tokens.isDark, text.relativeLuminance >= page.relativeLuminance else { return page.mixed(toward: .white, lift) }
        let secondary = tokens.textSecondary.withAlpha(1)
        var step = (lift * 100).rounded() / 100
        while step > 0 {
            let fill = page.mixed(toward: text, step)
            if secondary.contrast(with: tokens.hoverFill.composited(over: fill)) >= ThemeTokens.minimumTextContrast { return fill }
            step -= 0.01
        }
        return page
    }

    private static func refGroupFill(_ tokens: ThemeTokens, on surface: ThemeRGB) -> ThemeRGB {
        let ground = surface.withAlpha(1)
        let secondary = tokens.textSecondary.composited(over: ground)
        let floor = min(ThemeTokens.minimumTextContrast, secondary.contrast(with: ground))
        var steps = Int((tokens.groupFillTarget * 200).rounded())
        while steps > 0, secondary.contrast(with: tokens.textPrimary.withAlpha(Double(steps) / 200).composited(over: ground)) < floor {
            steps -= 1
        }
        return tokens.textPrimary.withAlpha(Double(steps) / 200)
    }

    private static func refMenuHighlightShare(_ tokens: ThemeTokens, on ground: ThemeRGB) -> Double {
        let ink = tokens.textPrimary.composited(over: ground)
        var share = 0.2
        while share > 0, ink.contrast(with: tokens.accent.withAlpha(share).composited(over: ground)) < ThemeTokens.minimumTextContrast {
            share = max(0, share - 0.01)
        }
        return share
    }

    private static func refDialogDeepened(_ fill: ThemeRGB, under ink: ThemeRGB) -> ThemeRGB {
        var deep = fill
        for _ in 0..<30 where ink.contrast(with: deep) < CmuxDialogButtonLook.minimumContrast + 0.05 {
            deep = deep.mixed(toward: .black, 0.04)
        }
        return deep
    }

    private static func refDialogReadable(_ ink: ThemeRGB, over surfaces: [ThemeRGB], minimum: Double) -> ThemeRGB {
        let target = minimum + 0.05
        var fitted = ink
        for _ in 0..<4 where !surfaces.allSatisfy({ fitted.contrast(with: $0) >= target }) {
            fitted = surfaces.reduce(fitted) { ThemeTokens.readable($0, over: $1, minimum: target) }
        }
        guard !surfaces.allSatisfy({ fitted.contrast(with: $0) >= target }) else { return fitted }
        func score(_ candidate: ThemeRGB) -> (reads: Int, worst: Double) {
            (surfaces.filter { candidate.contrast(with: $0) >= target }.count,
             surfaces.map { candidate.contrast(with: $0) }.min() ?? 0)
        }
        return [fitted, ThemeRGB.white, .black].max { score($0) < score($1) } ?? fitted
    }

    private static func refStatusDot(_ tokens: ThemeTokens, _ mark: StatusDotHue) -> ThemeRGB {
        let row = tokens.windowBackground.withAlpha(1)
        let rows = [row, tokens.selectionFill.composited(over: row), tokens.pressedFill.composited(over: row)]
        let start: ThemeRGB = if case .attention = mark { tokens.attention.withAlpha(1) } else { mark.hue(isDark: tokens.isDark) }
        let pole: ThemeRGB = row.relativeLuminance < 0.18 ? .white : .black
        var step = 0.0
        var candidate = start
        while step < 1, !rows.allSatisfy({ candidate.contrast(with: $0) >= ThemeTokens.minimumMarkContrast }) {
            step += 0.02
            candidate = start.mixed(toward: pole, step)
        }
        return candidate
    }

    private static func refSpinnerInk(_ tokens: ThemeTokens) -> ThemeRGB {
        let row = tokens.windowBackground.withAlpha(1)
        let rows = [row, tokens.hoverFill.composited(over: row), tokens.selectionFill.composited(over: row), tokens.pressedFill.composited(over: row)]
        var share = 0.66
        while share < 1 {
            let ink = tokens.textPrimary.withAlpha(tokens.textPrimary.alpha * share)
            if rows.allSatisfy({ ink.composited(over: $0).contrast(with: $0) >= ThemeTokens.minimumMarkContrast }) { break }
            share = min(1, share + 0.02)
        }
        return tokens.textPrimary.withAlpha(tokens.textPrimary.alpha * share)
    }

    // MARK: - Parity Tests

    @Test func webThemeCSSAndFixed3AndAppFontParity() {
        for i in 0...255 {
            let c = ThemeRGB(red: Double(i) / 255.0, green: Double((i * 73) % 256) / 255.0,
                             blue: Double((i * 197) % 256) / 255.0, alpha: Double(i) / 255.0)
            #expect(WebTheme.css(c) == Self.refCSS(c))
        }
        for alpha in [0.0, 0.001, 0.1, 0.125, 0.25, 0.5, 0.501, 0.999, 1.0] {
            let c = ThemeRGB(red: 0.123, green: 0.456, blue: 0.789, alpha: alpha)
            #expect(WebTheme.css(c) == Self.refCSS(c))
        }
        var outOfRange = ThemeRGB(red: 0.5, green: 0.5, blue: 0.5, alpha: 0.5)
        outOfRange.red = 1.5
        outOfRange.alpha = -0.2
        #expect(WebTheme.css(outOfRange) == Self.refCSS(outOfRange))

        let fixedSamples: [Double] = [
            0.0, -0.0, 0.0004, 0.0005, 0.0006, 0.0015, 0.0025, 0.1255, 0.2555, 0.3333, 0.5, 0.6666, 0.9995, 1.0,
            -0.0004, -0.0005, -1.2345, 42.5, 999_999.9994, 1e15, .infinity, -.infinity,
        ]
        for v in fixedSamples {
            #expect(WebThemeFormat.fixed3(v) == Self.refFixed3(v), "fixed3 mismatch for \(v)")
        }
        for i in 0...1000 {
            let v = Double(i) / 1000.0
            #expect(WebThemeFormat.fixed3(v) == Self.refFixed3(v))
        }

        let fonts: [String?] = [
            nil, "", "   \t  ", "Inter", "  SF Pro Text  ", "JetBrains\\Mono", "A\\\\B\\C",
            "Bad\"Quote", "Bad<Tag>", "Line\nBreak", "CR\rBreak", "VT\u{000B}Break", "FF\u{000C}Break",
            "NEL\u{0085}Break", "LS\u{2028}Break", "PS\u{2029}Break", "\u{00A0}Noto Sans JP\u{2003}", "😀 Emoji Font",
        ]
        for f in fonts {
            #expect(WebTheme.appFontStack(f) == Self.refAppFontStack(f), "appFontStack mismatch for \(String(describing: f))")
        }
    }

    @Test @MainActor func webThemePayloadJSONByteForByteParity() throws {
        let darkInput = ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0))
        let lightInput = ThemeInput(background: ThemeRGB(hex: 0xFAFAFC), foreground: ThemeRGB(hex: 0x1B1D24))
        for input in [darkInput, lightInput] {
            let theme = WebTheme(ThemeTokens.derive(from: input))
            #expect(theme.payloadJSON == Self.refPayloadJSON(theme))
        }

        let exotic: [String: String] = [
            "a/slash": "x/y\"z\\w",
            "ctrl": "a\u{0008}\u{000C}\n\r\t\u{0001}\u{001F}\u{007F}",
            "\u{E000}": "pua",
            "😀": "emoji",
            "日本語": "漢字",
            "normal": "rgba(12, 34, 56, 0.502)",
            "": "", "a-b": "1", "aa": "2", "a": "3", "aA": "4", "a0": "5", "a10": "6", "a2": "7",
        ]
        let refData = try JSONSerialization.data(withJSONObject: exotic, options: [.sortedKeys])
        let refStr = try #require(String(data: refData, encoding: .utf8))
        #expect(WebThemeJSON.sortedStringMapJSON(exotic) == refStr)
    }

    @Test func themeSwatchStripEdgeCaseParity() {
        let cases: [String] = [
            "",
            "# comment\nbackground = #1e1e2e\nforeground = #cdd6f4\npalette = 0=#45475a\npalette = 1=#f38ba8\npalette = 2=#a6e3a1\npalette = 3=#f9e2af\npalette = 4=#89b4fa\npalette = 5=#f5c2e7\npalette = 6=#94e2d5\npalette = 7=#bac2de\n",
            "background = #abc\r\nforeground = #11223380\r\npalette = 1=ff0000\r\npalette = +2 = #00ff00\r\npalette = 03 = #0000ff\r\n",
            "background = #112233\nbackground = invalid\nforeground = #ffffff\nforeground =\npalette = 1=#ff0000\npalette = 1=bad\npalette = 1=\n",
            "=background==#112233\n=palette==1==#445566\npalette = =#778899\n",
            "background\u{00A0}=\u{00A0}#123456\u{2028}foreground = #abcdef\u{2029}palette = 6 = #fedcba\u{0085}palette = 99 = #000000",
        ]
        for text in cases {
            #expect(ThemeSwatch.strip(themeFile: text) == Self.refThemeSwatchStrip(text), "ThemeSwatch mismatch on: \(text)")
        }
    }

    @Test func backdropLocationParity() {
        let coordInputs = [
            "", "+", "+12", "+3746-12225", "+374630-1222510", "-3352+15113", "-335205+1511230",
            "+0000+00000", "+12.4-123.5", "+1234AB-12345CD", "+3746", "3746-12225", "+3746-12225999",
            "+37😀-12225",
        ]
        for input in coordInputs {
            let table = "US\t\(input)\tTest/Zone\n"
            #expect(BackdropLocation.parseZoneTable(table) == Self.refParseZoneTable(table), "coord mismatch for \(input)")
        }

        let textInputs = [
            "", "37.77,-122.42", "  37.77 , -122.42\t ", "\u{00A0}37.77,-122.42\u{00A0}",
            "-90,180", "90,-180", "90.1,0", "0,180.1", "NaN,0", "inf,0", "1,2,3", "1", ",",
        ]
        for t in textInputs {
            #expect(BackdropLocation(text: t) == Self.refLocationInit(t), "init(text:) mismatch for \(t)")
        }

        if let realZoneTab = try? String(contentsOf: BackdropLocation.zoneTable, encoding: .utf8) {
            let fast = BackdropLocation.parseZoneTable(realZoneTab)
            let ref = Self.refParseZoneTable(realZoneTab)
            #expect(fast == ref)
            #expect(fast.count > 300)
        }
    }

    @Test func colorTransitionMixAndProgressParity() {
        let a = ThemeRGB(red: 0.2, green: 0.4, blue: 0.8, alpha: 0.5)
        let b = ThemeRGB(red: 0.9, green: 0.1, blue: 0.3, alpha: 1.0)
        let curves: [ColorTransition.Curve] = [
            .easeOut, .easeInOut, .linear, .cubicBezier(0.22, 1.0, 0.36, 1.0), .spring(SpringParameters(response: 0.35, dampingFraction: 0.85)),
        ]
        for space in [ThemeColorSpace.oklab, .srgb] {
            for curve in curves {
                let transition = ColorTransition(duration: 0.25, curve: curve, space: space)
                let start = transition.mix(a, b, fraction: 0)
                let end = transition.mix(a, b, fraction: 1)
                #expect(abs(start.red - a.red) < 1e-6 && abs(start.alpha - a.alpha) < 1e-6)
                #expect(abs(end.red - b.red) < 1e-6 && abs(end.alpha - b.alpha) < 1e-6)
                let midAB = transition.mix(a, b, fraction: 0.5)
                let midBA = transition.mix(b, a, fraction: 0.5)
                #expect(abs(midAB.red - midBA.red) < 1e-9 && abs(midAB.green - midBA.green) < 1e-9
                        && abs(midAB.blue - midBA.blue) < 1e-9 && abs(midAB.alpha - midBA.alpha) < 1e-9)
                for count in [1, 2, 24] {
                    #expect(transition.progressSamples(count: count) == Self.refProgressSamples(transition, count: count))
                }
            }
        }
    }

    @Test func contrastLoopsParityAcrossAllBundledThemes() throws {
        let themes = try CardNeverOpaqueTests.bundledThemes()
        #expect(themes.count > 600)
        let testColors = [ThemeRGB(hex: 0xD0312D), ThemeRGB(hex: 0x2F7CF6), ThemeRGB(hex: 0x808080), ThemeRGB(hex: 0xF5C2E7)]
        for theme in themes {
            let tokens = ThemeTokens.derive(from: theme.input)
            #expect(GlassMenuMaterial.veil(for: tokens) == Self.refVeil(for: tokens))
            #expect(GlassMenuMaterial.webClear(for: tokens) == Self.refWebClear(for: tokens))
            #expect(GlassMenuMaterial.webSecondaryInk(for: tokens) == Self.refWebSecondaryInk(for: tokens))
            #expect(tokens.spinnerInk == Self.refSpinnerInk(tokens))
            #expect(tokens.opaqueOverlayFill(lift: 0.14) == Self.refOpaqueOverlayFill(tokens, lift: 0.14))
            let popup = tokens.opaqueOverlayFill(lift: 0.14)
            #expect(tokens.groupFill(on: popup) == Self.refGroupFill(tokens, on: popup))
            #expect(tokens.menuHighlightShare(on: popup) == Self.refMenuHighlightShare(tokens, on: popup))
            #expect(tokens.glyphInk() == Self.refGlyphInk(tokens))
            #expect(CmuxDialogButtonLook.deepened(tokens.danger, under: .white) == Self.refDialogDeepened(tokens.danger, under: .white))
            for mark in StatusDotHue.allCases {
                #expect(tokens.statusDot(mark) == Self.refStatusDot(tokens, mark))
            }
            let menuSurfaces = CmuxDialogButtonLook.menuCardSurfaces(tokens)
            #expect(CmuxDialogButtonLook.readable(tokens.textPrimary, over: menuSurfaces) == Self.refDialogReadable(tokens.textPrimary, over: menuSurfaces, minimum: CmuxDialogButtonLook.minimumContrast))
            #expect(CmuxDialogButtonLook.readable(tokens.danger, over: menuSurfaces) == Self.refDialogReadable(tokens.danger, over: menuSurfaces, minimum: CmuxDialogButtonLook.minimumContrast))
            let ground = tokens.sidebarBackground.withAlpha(1)
            for c in testColors {
                #expect(GroupBackground.visible(c, over: ground) == Self.refVisible(c, over: ground))
                #expect(GroupBackground.glassFill(showing: c, over: ground) == Self.refGlassFill(showing: c, over: ground, opacity: GroupBackground.glassOpacity))
                #expect(tokens.chip(c, inks: .theme) == Self.refChip(tokens, c, inks: .theme))
                #expect(tokens.chip(c, inks: .onColor) == Self.refChip(tokens, c, inks: .onColor))
            }
        }
    }

    // MARK: - Release Microbenchmark Harness (active when CMUX_DESIGN_BENCH=1)

    @Test @MainActor func hotPathMicrobenchmarks() throws {
        let themes = try CardNeverOpaqueTests.bundledThemes()
        let sampleTokens = themes.prefix(64).map { ThemeTokens.derive(from: $0.input) }
        let webTheme = WebTheme(sampleTokens[0])
        let sampleColors = sampleTokens.flatMap { [$0.surfaceBackground, $0.textPrimary, $0.hoverFill, $0.accent] }
        let ghosttyFile = """
        # Catppuccin Mocha
        background = #1e1e2e
        foreground = #cdd6f4
        cursor-color = #f5e0dc
        selection-background = #585b70
        palette = 0=#45475a
        palette = 1=#f38ba8
        palette = 2=#a6e3a1
        palette = 3=#f9e2af
        palette = 4=#89b4fa
        palette = 5=#f5c2e7
        palette = 6=#94e2d5
        palette = 7=#bac2de
        palette = 8=#585b70
        palette = 9=#f38ba8
        palette = 10=#a6e3a1
        palette = 11=#f9e2af
        palette = 12=#89b4fa
        palette = 13=#f5c2e7
        palette = 14=#94e2d5
        palette = 15=#a6adc8
        """
        let zoneTab = (try? String(contentsOf: BackdropLocation.zoneTable, encoding: .utf8)) ?? "US\t+374630-1222510\tAmerica/Los_Angeles\n"
        let springTransition = ColorTransition(duration: 0.25, curve: .spring(SpringParameters(response: 0.35, dampingFraction: 0.85)), space: .oklab)
        let menuCards = sampleTokens.map { CmuxDialogButtonLook.menuCardSurfaces($0) }

        func measure(name: String, iters: Int, before: () -> Int, after: () -> Int) {
            var sink = 0
            for _ in 0..<min(iters / 10 + 1, 50) { sink &+= before(); sink &+= after() }
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iters { sink &+= before() }
            let t1 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iters { sink &+= after() }
            let t2 = DispatchTime.now().uptimeNanoseconds
            let beforeUs = Double(t1 - t0) / Double(iters) / 1000.0
            let afterUs = Double(t2 - t1) / Double(iters) / 1000.0
            let speedup = beforeUs / max(afterUs, 1e-9)
            let beforeCheck = before()
            let afterCheck = after()
            #expect(beforeCheck == afterCheck, "Benchmark parity mismatch for \(name)")
            print(String(format: "BENCH | %-34s | before=%8.3f us | after=%8.3f us | speedup=%6.2fx | sink=%d",
                         (name as NSString).utf8String!, beforeUs, afterUs, speedup, (sink ^ beforeCheck ^ afterCheck) & 0xFF))
        }

        measure(name: "WebTheme.css (256 colors)", iters: 300,
                before: { sampleColors.reduce(0) { $0 &+ Self.refCSS($1).utf8.count } },
                after: { sampleColors.reduce(0) { $0 &+ WebTheme.css($1).utf8.count } })

        measure(name: "WebTheme.payloadJSON", iters: 1000,
                before: { Self.refPayloadJSON(webTheme).utf8.count },
                after: { webTheme.payloadJSON.utf8.count })

        measure(name: "WebThemeFormat.fixed3 (1000 vals)", iters: 100,
                before: { (0..<1000).reduce(0) { $0 &+ Self.refFixed3(Double($1) / 1000.0).utf8.count } },
                after: { (0..<1000).reduce(0) { $0 &+ WebThemeFormat.fixed3(Double($1) / 1000.0).utf8.count } })

        measure(name: "WebTheme.appFontStack (1000x)", iters: 100,
                before: { (0..<1000).reduce(0) { $0 &+ Self.refAppFontStack($1 % 2 == 0 ? "  SF Pro Text  " : "JetBrains\\Mono").utf8.count } },
                after: { (0..<1000).reduce(0) { $0 &+ WebTheme.appFontStack($1 % 2 == 0 ? "  SF Pro Text  " : "JetBrains\\Mono").utf8.count } })

        measure(name: "ThemeSwatch.strip(themeFile:)", iters: 1000,
                before: { Self.refThemeSwatchStrip(ghosttyFile).count },
                after: { ThemeSwatch.strip(themeFile: ghosttyFile).count })

        measure(name: "BackdropLocation.parseZoneTable", iters: 100,
                before: { Self.refParseZoneTable(zoneTab).count },
                after: { BackdropLocation.parseZoneTable(zoneTab).count })

        measure(name: "GlassMenuMaterial.veil (64 themes)", iters: 100,
                before: { sampleTokens.reduce(0) { $0 &+ Int(Self.refVeil(for: $1) * 1000) } },
                after: { sampleTokens.reduce(0) { $0 &+ Int(GlassMenuMaterial.veil(for: $1) * 1000) } })

        measure(name: "GlassMenuMaterial.webClear (64x)", iters: 100,
                before: { sampleTokens.reduce(0) { $0 &+ Int(Self.refWebClear(for: $1) * 1000) } },
                after: { sampleTokens.reduce(0) { $0 &+ Int(GlassMenuMaterial.webClear(for: $1) * 1000) } })

        measure(name: "ThemeTokens.chip (64 themes)", iters: 100,
                before: { sampleTokens.reduce(0) { $0 &+ Int(Self.refChip($1, ThemeRGB(hex: 0xD0312D), inks: .onColor).fill.red * 1000) } },
                after: { sampleTokens.reduce(0) { $0 &+ Int($1.chip(ThemeRGB(hex: 0xD0312D), inks: .onColor).fill.red * 1000) } })

        measure(name: "ThemeTokens.glyphInk (64 themes)", iters: 300,
                before: { sampleTokens.reduce(0) { $0 &+ Int(Self.refGlyphInk($1).red * 1000) } },
                after: { sampleTokens.reduce(0) { $0 &+ Int($1.glyphInk().red * 1000) } })

        measure(name: "ColorTransition.progressSamples", iters: 1000,
                before: { Int(Self.refProgressSamples(springTransition, count: 24).last! * 1000) },
                after: { Int(springTransition.progressSamples(count: 24).last! * 1000) })

        measure(name: "StatusDot + Spinner (64 themes)", iters: 100,
                before: { sampleTokens.reduce(0) { $0 &+ Int(Self.refStatusDot($1, .error).red * 1000) &+ Int(Self.refSpinnerInk($1).alpha * 1000) } },
                after: { sampleTokens.reduce(0) { $0 &+ Int($1.statusDot(.error).red * 1000) &+ Int($1.spinnerInk.alpha * 1000) } })

        measure(name: "GroupBg visible+glassFill (64x)", iters: 300,
                before: { sampleTokens.reduce(0) { let g = $1.sidebarBackground.withAlpha(1); let v = Self.refVisible(g, over: g); return $0 &+ Int(Self.refGlassFill(showing: v, over: g, opacity: GroupBackground.glassOpacity).alpha * 1000) } },
                after: { sampleTokens.reduce(0) { let g = $1.sidebarBackground.withAlpha(1); let v = GroupBackground.visible(g, over: g); return $0 &+ Int(GroupBackground.glassFill(showing: v, over: g).alpha * 1000) } })

        measure(name: "DialogLook.readable (64 themes)", iters: 100,
                before: { zip(sampleTokens, menuCards).reduce(0) { $0 &+ Int(Self.refDialogReadable($1.0.danger, over: $1.1, minimum: 4.5).red * 1000) } },
                after: { zip(sampleTokens, menuCards).reduce(0) { $0 &+ Int(CmuxDialogButtonLook.readable($1.0.danger, over: $1.1, minimum: 4.5).red * 1000) } })
    }
}
