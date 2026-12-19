import AppKit
@testable import CmuxNextDesign
import Testing

/// `appearance.matchSystemGlass` (``DesignSettings/matchSystemGlass``): on by default, the glass that would take
/// the theme's tint draws the system's own material. Leo 2026-12-13: "it hsould be able to jsut inherit those by
/// default, switchable if desired".
@MainActor @Suite(.serialized) struct MatchSystemGlassTests {
    @Test func onByDefault() {
        #expect(DesignSettings().matchSystemGlass)
    }

    @Test func themeTintedGlassFollowsTheSystemUntilSwitchedOff() {
        let saved = DesignSettings.shared.matchSystemGlass
        defer { DesignSettings.shared.matchSystemGlass = saved }
        let prompt = OverlaySurfaceView(tone: .neutralGlass(.prompt))
        let transient = OverlaySurfaceView(tone: .neutralGlass(.transient))
        let dialog = OverlaySurfaceView(tone: .neutralGlass(.dialog))

        DesignSettings.shared.matchSystemGlass = true
        #expect(prompt.followsSystemMaterial, "the prompt over every app draws the system's glass")
        #expect(transient.followsSystemMaterial, "the transient material shares the theme-tint path")
        #expect(!dialog.followsSystemMaterial, "a gray-veiled style is already untinted on Liquid Glass")

        DesignSettings.shared.matchSystemGlass = false
        #expect(!prompt.followsSystemMaterial)
        #expect(!transient.followsSystemMaterial)
    }

    @Test func vibrancyFollowingTheSystemDrawsNoTintOverTheBlur() {
        let saved = DesignSettings.shared.matchSystemGlass
        defer { DesignSettings.shared.matchSystemGlass = saved }
        DesignSettings.shared.matchSystemGlass = true
        let surface = OverlaySurfaceView(material: .vibrancy, tone: .neutralGlass(.prompt))
        surface.applyTheme()
        let effect = surface.subviews.compactMap { $0 as? NSVisualEffectView }.first
        #expect(effect != nil)
        #expect(effect?.subviews.first?.layer?.backgroundColor == nil, "the blur shows as the system draws it")
    }
}
