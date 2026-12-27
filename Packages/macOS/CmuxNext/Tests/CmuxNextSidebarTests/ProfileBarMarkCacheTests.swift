import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// ``ProfileBarView`` caches tinted SF Symbol images and emoji CoreText measurements across
/// repeated repaints/swipe frames, invalidates on symbol/size/color changes, and never caches `nil`.
@MainActor @Suite struct ProfileBarMarkCacheTests {
    @Test func cachesTintedSymbolsByKeyAndInvalidatesOnColorOrSizeChange() throws {
        let model = SidebarModel()
        let bar = ProfileBarView(model: model)
        var lookups: [String] = []
        var allowWindowGlyph = false
        bar.markCache.resolveTintedSymbol = { name, _, _, _, _ in
            lookups.append(name)
            if name == "macwindow", !allowWindowGlyph { return nil }
            return NSImage(size: NSSize(width: 12, height: 12))
        }

        let lightInk = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        let darkInk = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)

        let rawFirst = bar.markCache.tintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: lightInk, appearance: bar.effectiveAppearance)
        let rawSecond = bar.markCache.tintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: lightInk, appearance: bar.effectiveAppearance)
        let first = try #require(rawFirst)
        let second = try #require(rawSecond)
        #expect(ObjectIdentifier(first) == ObjectIdentifier(second))
        #expect(lookups == ["terminal"])

        // Theme/appearance color change produces a fresh tinted image.
        let rawDark = bar.markCache.tintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: darkInk, appearance: bar.effectiveAppearance)
        let dark = try #require(rawDark)
        #expect(ObjectIdentifier(dark) != ObjectIdentifier(first))
        #expect(lookups == ["terminal", "terminal"])

        // Point-size change invalidates.
        let rawBigger = bar.markCache.tintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 16, weight: .regular, color: darkInk, appearance: bar.effectiveAppearance)
        let bigger = try #require(rawBigger)
        #expect(ObjectIdentifier(bigger) != ObjectIdentifier(dark))
        #expect(lookups == ["terminal", "terminal", "terminal"])

        // Nil lookup is not cached; once available, it resolves and caches.
        let miss = bar.markCache.tintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk, appearance: bar.effectiveAppearance)
        #expect(miss == nil)
        allowWindowGlyph = true
        let rawWin1 = bar.markCache.tintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk, appearance: bar.effectiveAppearance)
        let rawWin2 = bar.markCache.tintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk, appearance: bar.effectiveAppearance)
        let win1 = try #require(rawWin1)
        let win2 = try #require(rawWin2)
        #expect(ObjectIdentifier(win1) == ObjectIdentifier(win2))
        #expect(lookups == ["terminal", "terminal", "terminal", "macwindow", "macwindow"])
    }

    @Test func cachesEmojiSizeAcrossRepaintsAndInvalidatesOnFontOrEmojiChange() {
        let model = SidebarModel()
        let bar = ProfileBarView(model: model)
        var measured: [String] = []
        bar.markCache.measureEmojiSize = { emoji, font in
            measured.append("\(emoji)@\(Int(font.pointSize))")
            return NSSize(width: font.pointSize, height: font.pointSize)
        }

        let small = NSFont.systemFont(ofSize: 14)
        let large = NSFont.systemFont(ofSize: 18)
        let r1 = bar.markCache.emojiSize("🚀", font: small)
        let r2 = bar.markCache.emojiSize("🚀", font: small)
        let r3 = bar.markCache.emojiSize("🚀", font: large)
        let r4 = bar.markCache.emojiSize("🔥", font: large)
        #expect(r1 == NSSize(width: 14, height: 14))
        #expect(r2 == NSSize(width: 14, height: 14))
        #expect(r3 == NSSize(width: 18, height: 18))
        #expect(r4 == NSSize(width: 18, height: 18))
        #expect(measured == ["🚀@14", "🚀@18", "🔥@18"])
    }
}
