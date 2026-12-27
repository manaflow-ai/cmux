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

        let first = try #require(bar.cachedTintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: lightInk))
        let second = try #require(bar.cachedTintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: lightInk))
        #expect(ObjectIdentifier(first) == ObjectIdentifier(second))
        #expect(lookups == ["terminal"])

        // Theme/appearance color change produces a fresh tinted image.
        let dark = try #require(bar.cachedTintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 13, weight: .regular, color: darkInk))
        #expect(ObjectIdentifier(dark) != ObjectIdentifier(first))
        #expect(lookups == ["terminal", "terminal"])

        // Point-size change invalidates.
        let bigger = try #require(bar.cachedTintedSymbol("terminal", accessibilityDescription: "Dev", pointSize: 16, weight: .regular, color: darkInk))
        #expect(ObjectIdentifier(bigger) != ObjectIdentifier(dark))
        #expect(lookups == ["terminal", "terminal", "terminal"])

        // Nil lookup is not cached; once available, it resolves and caches.
        #expect(bar.cachedTintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk) == nil)
        allowWindowGlyph = true
        let win1 = try #require(bar.cachedTintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk))
        let win2 = try #require(bar.cachedTintedSymbol("macwindow", accessibilityDescription: nil, pointSize: 8, weight: .semibold, color: darkInk))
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
        #expect(bar.cachedEmojiSize("🚀", font: small) == NSSize(width: 14, height: 14))
        #expect(bar.cachedEmojiSize("🚀", font: small) == NSSize(width: 14, height: 14))
        #expect(bar.cachedEmojiSize("🚀", font: large) == NSSize(width: 18, height: 18))
        #expect(bar.cachedEmojiSize("🔥", font: large) == NSSize(width: 18, height: 18))
        #expect(measured == ["🚀@14", "🚀@18", "🔥@18"])
    }
}
