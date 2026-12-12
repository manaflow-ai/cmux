import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The sidebar reads the outer-inset tuning at every sidebar density. A look's explicit inset wins over the app density.
@MainActor @Suite(.serialized) struct SidebarInsetTokenTests {
    @Test(arguments: SidebarDensity.allCases)
    func theRowInsetIsTheTokensInset(density: SidebarDensity) {
        let settings = DesignSettings.shared
        let previousDensity = settings.sidebarSections.density
        let previousInset = settings.overrides[.sidebarRowInset]
        defer {
            settings.sidebarSections.density = previousDensity
            settings.setOverride(.sidebarRowInset, previousInset)
        }
        settings.sidebarSections.density = density
        settings.setOverride(.sidebarRowInset, nil)
        var tokens = DensityPreset.cozy.tokens
        tokens.tokens["sidebarRowInset"] = 11
        DensityTokens.$scoped.withValue(tokens) {
            #expect(SidebarDensityTokens.horizontalInset == Metrics.scale(11), "\(density)")
            settings.setOverride(.sidebarRowInset, 8)
            #expect(SidebarDensityTokens.horizontalInset == Metrics.scale(8), "\(density)")
        }
    }
}
