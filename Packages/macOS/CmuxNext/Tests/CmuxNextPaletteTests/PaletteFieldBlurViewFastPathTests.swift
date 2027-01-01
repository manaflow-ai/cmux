import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteFieldBlurViewFastPathTests {
    @Test func layoutCachesKeyAcrossSteadyStateAndUpdatesOnSizeChange() throws {
        let view = PaletteFieldBlurView(frame: NSRect(x: 0, y: 0, width: 420, height: 60))

        view.layout()
        let firstKey = try #require(view.appliedLayoutKey)
        let firstLocations = (view.layer?.mask as? CAGradientLayer)?.locations

        // Steady-state layout keeps cached key and locations.
        view.layout()
        #expect(view.appliedLayoutKey == firstKey)
        #expect((view.layer?.mask as? CAGradientLayer)?.locations == firstLocations)

        // Width-only resize updates cached bounds without altering vertical stop locations.
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 60)
        view.layout()
        let wideKey = try #require(view.appliedLayoutKey)
        #expect(wideKey != firstKey)
        #expect((view.layer?.mask as? CAGradientLayer)?.locations == firstLocations)

        // Height change updates both key and gradient locations.
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 80)
        view.layout()
        let tallKey = try #require(view.appliedLayoutKey)
        #expect(tallKey != wideKey)
        #expect((view.layer?.mask as? CAGradientLayer)?.locations != firstLocations)
    }
}
