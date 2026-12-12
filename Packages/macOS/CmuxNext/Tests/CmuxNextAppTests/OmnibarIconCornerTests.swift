import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Lawrence 2026-12-06, on the address bar's top-left corner with the tune icon in it: "top and left padding must be
/// identical". The field's icon sits as far from the bar's leading edge as from its top edge, at every density, in light
/// and in dark: its box (the chip's frame in the bar) and its drawn ink, each exactly. Before, the icon's x was a tab's
/// inset (8 pt at Default) and its y the bar's centered inset (7 pt); then, with the box square in its corner, the tune
/// glyph's ink still started half a point lower than it started in (6.5 top, 6.0 left at Ultra-compact).
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarIconCornerTests {
    /// The chip's distance from the bar's leading and top edges, and its ink's, in points.
    struct Corner: CustomStringConvertible {
        var boxLeft: CGFloat, boxTop: CGFloat, inkLeft: CGFloat, inkTop: CGFloat
        var description: String { "box \(boxLeft) left / \(boxTop) top, ink \(inkLeft) left / \(inkTop) top" }
    }

    static func corner(preset: DensityPreset, appearance: NSAppearance.Name) throws -> Corner {
        _ = NSApplication.shared
        let window = TwoXWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        let chrome = BrowserChromeView(tab: tab)
        chrome.frame = NSRect(x: 0, y: 0, width: 1000, height: 400)
        window.contentView = chrome
        chrome.layoutSubtreeIfNeeded()
        let bar = chrome.addressBar
        let chip = bar.chip
        let box = bar.convert(chip.bounds, from: chip)
        let boxTop = bar.isFlipped ? box.minY : bar.bounds.height - box.maxY
        // The chip at rest draws only its glyph (no hover plate): its lit pixels are the icon's ink.
        let pixels = try OmnibarTrailingGlyphsTests.alpha(chip)
        let rows = pixels.map { $0.max() ?? 0 }
        let columns = (0..<(pixels.first?.count ?? 0)).map { x in pixels.map { $0[x] }.max() ?? 0 }
        let top = try #require(rows.indices.first { rows[$0] > 0.02 }, "\(preset): the chip draws no glyph")
        let left = try #require(columns.indices.first { columns[$0] > 0.02 })
        return Corner(boxLeft: box.minX, boxTop: boxTop, inkLeft: box.minX + CGFloat(left) / 2, inkTop: boxTop + CGFloat(top) / 2)
    }

    @Test(arguments: DensityPreset.allCases)
    func theIconIsAsFarFromTheBarsSideAsFromItsTop(preset: DensityPreset) throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = preset.tokens
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let c = try Self.corner(preset: preset, appearance: appearance)
            print("OmnibarIconCorner \(preset) \(appearance.rawValue): \(c)")
            // One value places both (`OmnibarStyle.iconInset(icon:)`): the box's two insets are the same number.
            #expect(c.boxLeft == c.boxTop, "\(preset) \(appearance.rawValue): \(c)")
            // What the eye sees: the glyph's first lit column and first lit row are the same distance in. A glyph's ink is
            // not square in its box, so the chip moves its icon by the difference (`PageInfoChipButton.inkSkew`).
            #expect(c.inkLeft == c.inkTop, "\(preset) \(appearance.rawValue): \(c)")
        }
    }
}
