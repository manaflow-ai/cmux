import CmuxTheme
@testable import CmuxNextDesign
import Testing

/// Pages round every button as a tab (Lawrence 2026-11-12: "roundness of all buttons should match
/// roundness of tabs/workspaces"): the host hands them the one button corner as `--cmux-button-radius`,
/// which `--ds-radius-control` reads, in CSS px of the page's zoom.
@MainActor @Suite(.serialized) struct WebThemeButtonRadiusTests {
    @Test(arguments: Density.allCases)
    func pagesReadTheTabCorner(density: Density) {
        let design = DesignSettings.shared
        let saved = (design.density, design.chromeStyle)
        defer { (design.density, design.chromeStyle) = saved }
        design.density = density
        design.chromeStyle = .flat
        let input = ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0))
        let css = WebTheme(ThemeTokens.derive(from: input)).variables["--cmux-button-radius"]
        let expected = SidebarCardMetrics.px(Metrics.tabCornerRadius / max(DesignSettings.shared.uiScale, 0.01))
        #expect(css == expected, "\(density): pages read \(String(describing: css)), a tab is \(expected)")
    }

    @Test(arguments: Density.allCases)
    func shellUsesTabGapForBezelAndConcentricInnerButtons(density: Density) {
        let design = DesignSettings.shared
        let saved = (design.density, design.chromeStyle)
        defer { (design.density, design.chromeStyle) = saved }
        design.density = density
        design.chromeStyle = .shell
        let tabGap = PaneChromeMetrics.currentResolved(scale: 2).tabGap
        let layout = TabLayoutStyle.shell
        #expect(layout.bezelInset == tabGap)
        let cardR = layout.cardCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
        #expect(abs(cardR - max(Metrics.scale(6), Metrics.standardWindowCornerRadius - (tabGap + PaneTabRowRim.height))) < 0.001)
        if density == .comfortable {
            #expect(CornerFlush.isShellActive)
        }
        if CornerFlush.isShellActive {
            let side = Metrics.scale(24)
            let expectedButton = min(layout.innerCornerRadius(inset: max(0, (Metrics.tabHeight - side) / 2)), side / 2)
            #expect(abs(Metrics.buttonCornerRadius(proportionalTo: side) - expectedButton) < 0.001)
            let vars = WebTheme(ThemeTokens.derive(from: ThemeInput(background: ThemeRGB(hex: 0x101018), foreground: ThemeRGB(hex: 0xE8E8F0)))).variables
            let zoom = max(design.uiScale, 0.01)
            #expect(vars["--cmux-button-radius"] == SidebarCardMetrics.px(max(Metrics.scale(4), layout.innerCornerRadius(inset: tabGap)) / zoom))
            #expect(vars["--cmux-toolbar-button-radius"] == SidebarCardMetrics.px(min(max(Metrics.scale(4), layout.innerCornerRadius(inset: tabGap + Metrics.scale(2))), side / 2) / zoom))
        }
    }
}
