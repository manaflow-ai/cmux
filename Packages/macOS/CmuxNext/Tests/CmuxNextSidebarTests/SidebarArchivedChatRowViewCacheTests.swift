import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarArchivedChatRowViewCacheTests {
    @Test func cachesConfigureDetailMeasurementLayoutAndThemeLayer() {
        let row = SidebarArchivedChatRowView()
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 28)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        var configureWrites = 0
        var detailMeasures = 0
        var layoutPasses = 0
        var layerUpdates = 0
        row.onConfigureWrite = { configureWrites += 1 }
        row.measureDetailWidth = { label in
            detailMeasures += 1
            return label.naturalSize.width
        }
        row.onLayoutPass = { layoutPasses += 1 }
        row.onUpdateLayer = { layerUpdates += 1 }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let chat = SidebarArchivedChat(id: "c1", title: "Debug build", project: "cmux", archivedAt: now.addingTimeInterval(-3600))
        row.configure(chat, now: now)
        row.configure(chat, now: now)
        #expect(configureWrites == 1)

        row.layout()
        row.layout()
        #expect(detailMeasures == 1)
        #expect(layoutPasses == 1)

        // Resize re-runs layout while reusing cached detail width measurement.
        row.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        row.layout()
        #expect(detailMeasures == 1)
        #expect(layoutPasses == 2)

        // updateLayer caches resolved theme colors across steady passes.
        row.updateLayer()
        row.updateLayer()
        #expect(layerUpdates == 1)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.updateLayer()
        #expect(layerUpdates == 2)
        row.updateLayer()
        #expect(layerUpdates == 2)

        // Density change invalidates LayoutKey cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            row.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            row.layout()
        }
        #expect(layoutPasses > afterCompact)
    }
}
