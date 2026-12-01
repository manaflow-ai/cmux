import AppKit
import CmuxAgentBrands
import Foundation
import Testing

/// Leo, 2026-12-01, on agent marks whited out to the view's tint: he never asked for the Anthropic mark
/// to be whited out, so the Antigravity (Gemini) mark must not be either. Every provider mark on the
/// menu bar, sidebar rows, palette and rail draws in its owner's colors, on light and on dark: this
/// renders every catalog mark both ways and fails when one comes out as a template or a flat tint.
@MainActor
struct ProviderMarkColorsTests {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The opaque pixels' colors, bucketed by 32 per channel, drawn under `appearance`.
    static func colors(_ image: NSImage, appearance: NSAppearance.Name, side: Int = 48) -> [UInt32: Int] {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else { return [:] }
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
        }
        var out: [UInt32: Int] = [:]
        for y in 0 ..< side {
            for x in 0 ..< side {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.9 else { continue }
                let r = UInt32(color.redComponent * 255) / 32, g = UInt32(color.greenComponent * 255) / 32
                let b = UInt32(color.blueComponent * 255) / 32
                out[r << 16 | g << 8 | b, default: 0] += 1
            }
        }
        return out
    }

    static func chroma(_ rgb: UInt32) -> Int {
        let r = Int(rgb >> 16 & 0xFF), g = Int(rgb >> 8 & 0xFF), b = Int(rgb & 0xFF)
        return max(r, g, b) - min(r, g, b)
    }

    /// The colors the catalog gives a mark (its tone and each path's) for one theme.
    static func tones(_ spec: AgentBrandSpec, dark: Bool) -> Set<UInt32> {
        Set([spec.tone.rgb(dark: dark)] + spec.paths.compactMap { $0.tone?.rgb(dark: dark) })
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func everyProviderMarkDrawsItsOwnColors(appearance: NSAppearance.Name) throws {
        let dark = appearance == .darkAqua
        var flat: [String] = []
        for brand in AgentBrandID.allCases {
            guard let spec = AgentBrandCatalog.spec(for: brand) else { continue }
            let image = try #require(AgentBrandCatalog.brandImage(brand: brand.rawValue, size: 24), "\(brand.rawValue) has a mark")
            #expect(!image.isTemplate, "\(brand.rawValue)'s mark is not a template a view tints")
            let drawn = Self.colors(image, appearance: appearance)
            let expected = Self.tones(spec, dark: dark)
            // A colored brand shows color: a mark drawn in the tint alone has no chroma.
            if expected.contains(where: { Self.chroma($0) > 48 }) {
                let shown = drawn.keys.contains { key in
                    let r = Int(key >> 16) * 32, g = Int(key >> 8 & 0xFF) * 32, b = Int(key & 0xFF) * 32
                    return max(r, g, b) - min(r, g, b) > 48
                }
                if !shown { flat.append(brand.rawValue) }
            }
            // A many-colored brand shows more than one color.
            if Set(expected.map { $0 & 0xE0E0E0 }).count > 1, drawn.filter({ $0.value > 3 }).count < 2 {
                flat.append("\(brand.rawValue) (one color of \(expected.count))")
            }
        }
        #expect(flat.isEmpty, "marks drawn as a flat tint on \(dark ? "dark" : "light"): \(flat)")
    }

    @Test func antigravityAndClaudeKeepTheirColors() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let gemini = Self.colors(try #require(AgentBrandCatalog.brandImage(brand: "gemini", size: 24)), appearance: appearance)
            #expect(gemini.filter { $0.value > 3 }.count >= 3, "Gemini's sparkle draws its blue, green, red and yellow")
            let claude = Self.colors(try #require(AgentBrandCatalog.brandImage(brand: "claude", size: 24)), appearance: appearance)
            #expect(claude.keys.contains { $0 >> 16 >= 5 && $0 & 0xFF <= 4 }, "Claude's mark draws its orange")
        }
    }

    /// The named surfaces draw marks through `brandImage`, never the mono `templateImage` a view tints.
    @Test func surfacesDoNotWhiteOutProviderMarks() throws {
        let sources = [
            "Sources/CmuxNextAgentLanes/AgentPriorityChats.swift",
            "Sources/CmuxNextSidebar/Views/WorkspaceRowView+StatusGlyph.swift",
            "Sources/CmuxNextSidebar/Views/Sections/SidebarItemRowView.swift",
            "Sources/CmuxNextSidebar/Views/WorkspaceTabHoverCardRow.swift",
            "Sources/CmuxNextSidebar/Views/Priority/SidebarPriorityRowView.swift",
            "Sources/CmuxNextPalette/PaletteChromeViews.swift",
            "Sources/CmuxNextPalette/PaletteRowCell.swift",
            "Sources/CmuxNextDesign/Overlay/NativePopupRailTab.swift",
        ]
        for path in sources {
            let text = try String(contentsOf: Self.packageRoot.appending(path: path), encoding: .utf8)
            #expect(!text.contains("templateImage(brand:"), "\(path) whites out a provider mark")
            #expect(text.contains("brandImage(brand:"), "\(path) draws provider marks in their colors")
        }
    }
}
