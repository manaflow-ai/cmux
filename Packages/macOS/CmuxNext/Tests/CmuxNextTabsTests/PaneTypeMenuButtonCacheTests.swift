import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite("PaneTypeMenuButton layout cache")
struct PaneTypeMenuButtonCacheTests {
    @Test("repeated layout reuses chevron CGPath and invalidates on bounds, style, or inline change")
    func reusesChevronPathAcrossRepeatedLayouts() throws {
        let button = PaneTypeMenuButton(frame: NSRect(x: 0, y: 0, width: 18, height: 24))
        button.style = .split
        button.layoutSubtreeIfNeeded()
        let firstPath = try #require(button.chevronLayer.path)

        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        let secondPath = try #require(button.chevronLayer.path)
        #expect(secondPath === firstPath)

        button.frame = NSRect(x: 0, y: 0, width: 22, height: 24)
        button.layoutSubtreeIfNeeded()
        let resizedPath = try #require(button.chevronLayer.path)
        #expect(resizedPath !== firstPath)

        button.inline = true
        button.layoutSubtreeIfNeeded()
        let inlinePath = try #require(button.chevronLayer.path)
        #expect(inlinePath !== resizedPath)

        button.style = .circles
        button.layoutSubtreeIfNeeded()
        let circlesPath = try #require(button.chevronLayer.path)
        #expect(circlesPath !== inlinePath)
    }

    @Test func cachesChevronPathLayoutAndResolvedThemeColors() {
        let button = PaneTypeMenuButton(frame: NSRect(x: 0, y: 0, width: 28, height: 24))
        button.style = .split
        var layoutRebuilds = 0
        var colorUpdates = 0
        button.onLayoutRebuild = { layoutRebuilds += 1 }
        button.onUpdateColors = { colorUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(button)

        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)

        DensityTokens.$scoped.withValue(tight) {
            button.layout()
            let afterFirstLayout = layoutRebuilds
            let afterLightColors = colorUpdates
            #expect(afterFirstLayout >= 1)

            button.layout()
            #expect(layoutRebuilds == afterFirstLayout)
            #expect(colorUpdates == afterLightColors)

            button.isHighlighted = false
            #expect(colorUpdates == afterLightColors)

            button.isHighlighted = true
            #expect(colorUpdates > afterLightColors)
        }

        let afterTightLayout = layoutRebuilds
        DensityTokens.$scoped.withValue(wide) {
            button.layout()
            #expect(layoutRebuilds > afterTightLayout)
        }

        let beforeDark = colorUpdates
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates > beforeDark)
    }
}
