import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct PresenceDotsViewCacheTests {
    @Test func cachesConfigureOverflowSizeLayoutAndThemeColors() {
        let view = PresenceDotsView(frame: NSRect(x: 0, y: 0, width: 80, height: 18))
        var configures = 0
        var overflowMeasures = 0
        var layoutPasses = 0
        var layerUpdates = 0
        view.measureOverflowSize = { label in
            overflowMeasures += 1
            return label.naturalSize
        }
        view.onConfigure = { configures += 1 }
        view.onLayoutPass = { layoutPasses += 1 }
        view.onUpdateLayer = { layerUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        let agents = (1...4).map { SidebarPresence(id: "agent-\($0)", name: "Agent \($0)", activity: .editing) }
        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            view.configure(agents)
            #expect(configures == 1)

            view.configure(agents)
            #expect(configures == 1)

            _ = view.preferredWidth
            view.layout()
            #expect(overflowMeasures == 1)
            #expect(layoutPasses == 1)

            view.layout()
            #expect(overflowMeasures == 1)
            #expect(layoutPasses == 1)
        }

        DensityTokens.$scoped.withValue(wide) {
            view.layout()
            #expect(layoutPasses == 2)
        }

        view.updateLayer()
        let afterLight = layerUpdates
        view.updateLayer()
        #expect(layerUpdates == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.updateLayer()
        #expect(layerUpdates > afterLight)
    }
}
