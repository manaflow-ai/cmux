import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingAvatarCacheTests {
    @Test func cachesNameScaleInkMeasurementsAndLayoutPasses() {
        let view = HomeChiefOnboardingAvatar(frame: NSRect(x: 0, y: 0, width: 42, height: 42))
        var showWrites = 0
        var scaleWrites = 0
        var inkApplies = 0
        var heightMeasures = 0
        var layoutPasses = 0

        view.onShowWrite = { showWrites += 1 }
        view.onApplyScale = { scaleWrites += 1 }
        view.onApplyInk = { inkApplies += 1 }
        view.measureLabelHeight = { label in
            heightMeasures += 1
            return ceil(label.intrinsicContentSize.height)
        }
        view.onLayoutPass = { layoutPasses += 1 }

        // Default scale (1) was already applied during init.
        view.applyScale(1)
        #expect(scaleWrites == 0)

        view.show(name: "Ada Lovelace")
        view.show(name: "Ada Lovelace")
        #expect(showWrites == 1)

        view.applyInk(.light)
        view.applyInk(.light)
        #expect(inkApplies == 1)

        view.applyInk(.dark)
        view.applyInk(.dark)
        #expect(inkApplies == 2)

        view.layout()
        #expect(heightMeasures == 2)
        #expect(layoutPasses == 1)

        // Repeat layout at identical bounds and fonts reuses cached measurements and skips work.
        view.layout()
        #expect(heightMeasures == 2)
        #expect(layoutPasses == 1)

        // Scale change invalidates cached label heights and layout.
        view.applyScale(1.25)
        #expect(scaleWrites == 1)
        view.layout()
        #expect(heightMeasures == 4)
        #expect(layoutPasses == 2)

        // Bounds resize invalidates layout without re-measuring unchanged fonts/text.
        view.frame = NSRect(x: 0, y: 0, width: 52, height: 52)
        view.layout()
        #expect(heightMeasures == 4)
        #expect(layoutPasses == 3)
    }
}
