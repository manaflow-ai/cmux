import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingSegmentsCacheTests {
    @Test func cachesScaleInkAndLayoutPasses() {
        let segments = HomeChiefOnboardingSegments(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        var scaleApplies = 0
        var inkApplies = 0
        var layoutPasses = 0
        segments.onApplyScale = { scaleApplies += 1 }
        segments.onApplyInk = { inkApplies += 1 }
        segments.onLayoutPass = { layoutPasses += 1 }

        segments.setItems([(value: "low", title: "Low"), (value: "high", title: "High")])
        segments.selected = "high"
        #expect(segments.buttons.map(\.isOn) == [false, true])

        segments.applyScale(1)
        #expect(scaleApplies == 0)

        segments.layout()
        #expect(layoutPasses == 1)
        segments.layout()
        #expect(layoutPasses == 1)

        segments.applyInk(.light, hover: HomeChiefOnboardingInk.light.hover)
        #expect(inkApplies == 1)
        segments.applyInk(.light, hover: HomeChiefOnboardingInk.light.hover)
        #expect(inkApplies == 1)

        segments.applyInk(.dark, hover: HomeChiefOnboardingInk.dark.hover)
        #expect(inkApplies == 2)

        segments.applyScale(1.25)
        #expect(scaleApplies == 1)
        segments.layout()
        #expect(layoutPasses == 2)
    }
}
