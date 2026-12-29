import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import MessagesLabHome
import Testing

@MainActor @Suite struct HomeLinkPreviewCardViewCacheTests {
    @Test func skipsIdenticalConfigureBodyAndCachesResolvedColors() {
        let card = HomeLinkPreviewCardView()
        card.resolveSymbol = { _ in NSImage(size: NSSize(width: 14, height: 14)) }
        var bodyConfigures = 0
        var colorApplies = 0
        card.onConfigureBody = { bodyConfigures += 1 }
        card.onApplyColors = { colorApplies += 1 }
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(card)

        let preview = HomeLinkPreview(kind: .terminal, title: "Build", place: "~/cmux", status: "Open",
                                      statusTone: .success, lines: ["ok"], monospaced: true)
        let tight = DensityTokens(id: "tight", name: "Tight", spacing: 0.5)
        let wide = DensityTokens(id: "wide", name: "Wide", spacing: 2.0)
        DensityTokens.$scoped.withValue(tight) {
            card.configure(preview)
        }
        #expect(bodyConfigures == 1)
        let afterFirst = colorApplies

        DensityTokens.$scoped.withValue(tight) {
            card.configure(preview)
        }
        #expect(bodyConfigures == 1)
        #expect(colorApplies == afterFirst)

        DensityTokens.$scoped.withValue(wide) {
            card.configure(preview)
        }
        #expect(bodyConfigures == 2)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.applyColors()
        #expect(colorApplies > afterFirst)

        let updated = HomeLinkPreview(kind: .terminal, title: "Build 2", place: "~/cmux", status: "Closed",
                                      statusTone: .danger, lines: ["fail"], monospaced: true)
        DensityTokens.$scoped.withValue(wide) {
            card.configure(updated)
        }
        #expect(bodyConfigures == 3)
    }
}
