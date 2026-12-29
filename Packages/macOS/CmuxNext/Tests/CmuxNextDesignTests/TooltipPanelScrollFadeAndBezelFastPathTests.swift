import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows)
struct TooltipPanelScrollFadeAndBezelFastPathTests {
    @Test func tooltipPanelCachesShadowAndLegibilityColorsAcrossShows() throws {
        let panel = TooltipPanel()
        defer { panel.closeAfterTest() }
        let appearance = try #require(NSAppearance(named: .darkAqua))
        panel.show(text: "Open Settings", shortcut: "⌘,", scope: .app, appearance: appearance)
        let shadow1 = try #require(panel.appliedShadowState)
        let legibility1 = try #require(panel.appliedLegibilityColor)

        panel.show(text: "Open Settings", shortcut: "⌘,", scope: .app, appearance: appearance)
        #expect(panel.appliedShadowState == shadow1)
        #expect(panel.appliedLegibilityColor == legibility1)
    }

    @Test func scrollEdgeFadeColorsMatchAlphasAcrossAllFourEdgeCombinations() {
        for raw in 0..<4 {
            let edges = ScrollEdges(rawValue: raw)
            let alphas = ScrollEdgeFadeView.alphas(for: edges)
            let colors = ScrollEdgeFadeView.colors(for: edges)
            #expect(colors.count == alphas.count)
            for (color, alpha) in zip(colors, alphas) {
                #expect(abs(color.alpha - alpha) < 0.001)
            }
        }
    }

    @Test func themedBezelButtonCachesBezelColorAcrossAppearancePasses() throws {
        let button = ThemedBezelButton(frame: .zero)
        let bezel1 = try #require(button.appliedBezelColor)
        button.viewDidChangeEffectiveAppearance()
        #expect(button.appliedBezelColor == bezel1)
    }
}
