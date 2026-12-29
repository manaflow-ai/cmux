import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct PageInfoAndDevToolsDividerFastPathTests {
    @Test func pageInfoChipButtonCachesTintFillAndLayoutKey() throws {
        let chip = PageInfoChipButton(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        chip.indicator = PageInfoIndicator(symbol: PageInfoIndicator.notSecureSymbol, label: .notSecure,
                                           tone: .danger, isTriggerable: true)
        let tint1 = try #require(chip.appliedTintState)
        chip.repaintInk()
        #expect(chip.appliedTintState == tint1)

        chip.viewDidChangeEffectiveAppearance()
        let fill1 = try #require(chip.appliedFillState)
        chip.viewDidChangeEffectiveAppearance()
        #expect(chip.appliedFillState == fill1)

        chip.layoutSubtreeIfNeeded()
        let layout1 = try #require(chip.cachedLayoutKey)
        chip.needsLayout = true
        chip.layoutSubtreeIfNeeded()
        #expect(chip.cachedLayoutKey == layout1)
    }

    @Test func devToolsDividerCachesGlowPlacementKeyAcrossSameSizeCalls() throws {
        let divider = CEFDevToolsDivider(frame: NSRect(x: 0, y: 0, width: 6, height: 200))
        divider.setFrameSize(NSSize(width: 6, height: 240))
        let key1 = try #require(divider.cachedGlowKey)
        #expect(key1.boundsSize == NSSize(width: 6, height: 240))

        divider.setFrameSize(NSSize(width: 6, height: 240))
        #expect(divider.cachedGlowKey == key1)
    }
}
